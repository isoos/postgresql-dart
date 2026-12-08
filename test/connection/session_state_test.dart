import 'package:postgres/src/connection/session_state.dart';
import 'package:test/test.dart';

void main() {
  /// Feeds [events] (`tag` or `rfq:idle` / `rfq:tx`) as the server would send
  /// them, with the hints of [sql] for every command tag.
  SessionStateTracker run(String sql, List<String> events) {
    final tracker = SessionStateTracker();
    final hints = scanSessionHints(sql);
    for (final e in events) {
      switch (e) {
        case 'rfq:idle':
          tracker.readyForQuery(inTransaction: false);
        case 'rfq:tx':
          tracker.readyForQuery(inTransaction: true);
        default:
          tracker.commandComplete(e, hints);
      }
    }
    return tracker;
  }

  group('outside a transaction', () {
    test('plain statements leave nothing behind', () {
      for (final (sql, tag) in [
        ('SELECT 1', 'SELECT 1'),
        ("INSERT INTO t (a) VALUES ('set the table')", 'INSERT 0 1'),
        ('UPDATE t SET a = 1', 'UPDATE 1'),
        (
          'INSERT INTO t VALUES (1) ON CONFLICT (id) DO UPDATE SET a = 2',
          'INSERT 0 1',
        ),
        ('SELECT "temp", "load", lo_value FROM t', 'SELECT 3'),
        ('SELECT temp FROM weather', 'SELECT 3'),
        ('SELECT pg_advisory_xact_lock(1)', 'SELECT 1'),
        ('CREATE TABLE temp_x (a int)', 'CREATE TABLE'),
      ]) {
        final t = run(sql, [tag, 'rfq:idle']);
        expect(t.isDirty, isFalse, reason: sql);
        expect(t.mayHoldLocks, isFalse, reason: sql);
      }
    });

    test('state changing statements are detected', () {
      for (final (sql, tag) in [
        ("SET application_name = 'x'", 'SET'),
        ('SET SESSION statement_timeout = 0', 'SET'),
        ('SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY', 'SET'),
        ("SELECT set_config('search_path', 'a', false)", 'SELECT 1'),
        ('LISTEN chan', 'LISTEN'),
        ('PREPARE p AS SELECT 1', 'PREPARE'),
        ('DECLARE c CURSOR WITH HOLD FOR SELECT 1', 'DECLARE CURSOR'),
        ("LOAD 'auto_explain'", 'LOAD'),
        ('CREATE TEMP TABLE t (a int)', 'CREATE TABLE'),
        ('CREATE TEMPORARY VIEW v AS SELECT 1', 'CREATE VIEW'),
        ('SELECT * INTO TEMP t FROM u', 'SELECT 2'),
        ('SELECT lo_open(1, 2)', 'SELECT 1'),
        ('SELECT pg_try_advisory_lock(1)', 'SELECT 1'),
      ]) {
        expect(run(sql, [tag, 'rfq:idle']).isDirty, isTrue, reason: sql);
      }
    });

    test('transaction scoped statements are not session state', () {
      for (final (sql, tag) in [
        ('SET LOCAL statement_timeout = 0', 'SET'),
        ('SET TRANSACTION ISOLATION LEVEL SERIALIZABLE', 'SET'),
        ('SET TRANSACTION SNAPSHOT 00000003-0000001B-1', 'SET'),
        ('DECLARE c CURSOR FOR SELECT 1', 'DECLARE CURSOR'),
        ('DECLARE c CURSOR WITHOUT HOLD FOR SELECT 1', 'DECLARE CURSOR'),
      ]) {
        expect(run(sql, [tag, 'rfq:idle']).isDirty, isFalse, reason: sql);
      }
    });

    test('session advisory locks are tracked', () {
      final t = run('SELECT pg_advisory_lock(1)', ['SELECT 1', 'rfq:idle']);
      expect(t.isDirty, isTrue);
      expect(t.mayHoldLocks, isTrue);
    });
  });

  group('inside a transaction block', () {
    SessionStateTracker block(String sql, String end, {String? endSql}) {
      final t = SessionStateTracker();
      t.commandComplete('BEGIN', SqlSessionHints.none);
      t.readyForQuery(inTransaction: true);
      t.commandComplete('SET', scanSessionHints(sql));
      t.readyForQuery(inTransaction: true);
      t.commandComplete(end, SqlSessionHints.none);
      t.readyForQuery(inTransaction: end == 'SAVEPOINT');
      return t;
    }

    test('SET is kept on commit and dropped on rollback', () {
      expect(block('SET a = 1', 'COMMIT').isDirty, isTrue);
      expect(block('SET a = 1', 'ROLLBACK').isDirty, isFalse);
    });

    test('SET LOCAL and SET TRANSACTION never count', () {
      expect(block('SET LOCAL a = 1', 'COMMIT').isDirty, isFalse);
      expect(
        block('SET TRANSACTION ISOLATION LEVEL SERIALIZABLE', 'COMMIT').isDirty,
        isFalse,
      );
    });

    test('a rollback to a savepoint keeps what is pending', () {
      final t = SessionStateTracker();
      t.commandComplete('BEGIN', SqlSessionHints.none);
      t.commandComplete('SET', scanSessionHints('SET a = 1'));
      t.commandComplete('SAVEPOINT', SqlSessionHints.none);
      t.readyForQuery(inTransaction: true);
      t.commandComplete('ROLLBACK', SqlSessionHints.none); // ROLLBACK TO
      t.readyForQuery(inTransaction: true);
      expect(t.isDirty, isFalse);
      t.commandComplete('COMMIT', SqlSessionHints.none);
      t.readyForQuery(inTransaction: false);
      expect(t.isDirty, isTrue);
    });

    test('a failed transaction rolled back drops what is pending', () {
      final t = SessionStateTracker();
      t.commandComplete('BEGIN', SqlSessionHints.none);
      t.commandComplete('SET', scanSessionHints('SET a = 1'));
      t.readyForQuery(inTransaction: true);
      t.readyForQuery(inTransaction: true); // error, status E
      t.commandComplete('ROLLBACK', SqlSessionHints.none);
      t.readyForQuery(inTransaction: false);
      expect(t.isDirty, isFalse);
    });

    test('session advisory locks survive a rollback', () {
      final t = SessionStateTracker();
      t.commandComplete('BEGIN', SqlSessionHints.none);
      t.commandComplete(
        'SELECT 1',
        scanSessionHints('SELECT pg_advisory_lock(1)'),
      );
      t.commandComplete('ROLLBACK', SqlSessionHints.none);
      t.readyForQuery(inTransaction: false);
      expect(t.mayHoldLocks, isTrue);
      expect(t.isDirty, isTrue);
    });

    test('statements after a rollback in the same exchange stay pending', () {
      final t = SessionStateTracker();
      t.commandComplete('BEGIN', SqlSessionHints.none);
      t.commandComplete('SET', scanSessionHints('SET a = 1'));
      t.commandComplete('ROLLBACK', SqlSessionHints.none);
      t.commandComplete('BEGIN', SqlSessionHints.none);
      t.readyForQuery(inTransaction: true);
      expect(t.isDirty, isTrue); // conservative
    });
  });
}
