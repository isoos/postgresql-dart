import 'package:meta/meta.dart';

/// What the text of a statement hints about the server session state it may
/// leave behind. The hints are only used together with the command tag the
/// server answers with (see [SessionStateTracker]), so they are deliberately
/// cheap: one pass over the code units, no regular expressions, and no
/// handling of quotes or comments. A false hint costs at most one extra reset.
@internal
class SqlSessionHints {
  /// A `SET` that is not `SET LOCAL` or `SET TRANSACTION`.
  final bool sessionSet;

  /// A cursor `WITH HOLD`, which outlives its transaction.
  final bool hold;

  /// `TEMP` or `TEMPORARY`.
  final bool temp;

  /// An `INTO` clause (`SELECT ... INTO TEMP`).
  final bool into;

  /// A call of `set_config(...)` or `lo_*(...)`.
  final bool stateFunction;

  /// A call of a session-level advisory lock function (the `_xact_` variants
  /// release themselves).
  final bool sessionLock;

  const SqlSessionHints({
    this.sessionSet = false,
    this.hold = false,
    this.temp = false,
    this.into = false,
    this.stateFunction = false,
    this.sessionLock = false,
  });

  static const none = SqlSessionHints();
}

const _a = 0x61, _z = 0x7a, _upperA = 0x41, _upperZ = 0x5a;
const _zero = 0x30, _nine = 0x39, _underscore = 0x5f, _paren = 0x28;

bool _isWordChar(int c) =>
    (c >= _a && c <= _z) ||
    (c >= _upperA && c <= _upperZ) ||
    (c >= _zero && c <= _nine) ||
    c == _underscore;

bool _isSpace(int c) => c == 0x20 || (c >= 0x09 && c <= 0x0d);

int _lower(int c) => c >= _upperA && c <= _upperZ ? c + 0x20 : c;

bool _startsWith(String sql, int start, int end, String lower) {
  if (end - start < lower.length) return false;
  for (var k = 0; k < lower.length; k++) {
    if (_lower(sql.codeUnitAt(start + k)) != lower.codeUnitAt(k)) {
      return false;
    }
  }
  return true;
}

bool _wordEquals(String sql, int start, int end, String lower) =>
    end - start == lower.length && _startsWith(sql, start, end, lower);

/// Scans [sql] for [SqlSessionHints].
@internal
SqlSessionHints scanSessionHints(String sql) {
  var sessionSet = false;
  var hold = false;
  var temp = false;
  var into = false;
  var stateFunction = false;
  var sessionLock = false;

  // The previous word was `set` / `without`.
  var afterSet = false;
  var afterWithout = false;

  final n = sql.length;
  var i = 0;
  while (i < n) {
    if (!_isWordChar(sql.codeUnitAt(i))) {
      i++;
      continue;
    }
    final start = i;
    while (i < n && _isWordChar(sql.codeUnitAt(i))) {
      i++;
    }
    final len = i - start;

    final wasAfterSet = afterSet;
    final wasAfterWithout = afterWithout;
    afterSet = false;
    afterWithout = false;

    // A word right after `set` decides whether the `set` is session-wide.
    if (wasAfterSet &&
        !_wordEquals(sql, start, i, 'local') &&
        !_wordEquals(sql, start, i, 'transaction')) {
      sessionSet = true;
    }

    switch (len) {
      case 3:
        if (_wordEquals(sql, start, i, 'set')) afterSet = true;
      case 4:
        if (_wordEquals(sql, start, i, 'temp')) {
          temp = true;
        } else if (_wordEquals(sql, start, i, 'into')) {
          into = true;
        } else if (_wordEquals(sql, start, i, 'hold') && !wasAfterWithout) {
          hold = true;
        }
      case 7:
        if (_wordEquals(sql, start, i, 'without')) afterWithout = true;
      case 9:
        if (_wordEquals(sql, start, i, 'temporary')) temp = true;
    }

    // Function-like hints only count when called, so that a column named
    // `lo_value` does not.
    final isFunction =
        (len >= 3 && _startsWith(sql, start, i, 'lo_')) ||
        _wordEquals(sql, start, i, 'set_config') ||
        _startsWith(sql, start, i, 'pg_advisory_lock') ||
        _startsWith(sql, start, i, 'pg_try_advisory_lock');
    if (isFunction) {
      var j = i;
      while (j < n && _isSpace(sql.codeUnitAt(j))) {
        j++;
      }
      if (j < n && sql.codeUnitAt(j) == _paren) {
        stateFunction = true;
        if (_startsWith(sql, start, i, 'pg_')) sessionLock = true;
      }
    }
  }
  return (sessionSet || hold || temp || into || stateFunction || sessionLock)
      ? SqlSessionHints(
          sessionSet: sessionSet,
          hold: hold,
          temp: temp,
          into: into,
          stateFunction: stateFunction,
          sessionLock: sessionLock,
        )
      : SqlSessionHints.none;
}

/// Tracks whether the server session may hold state that outlives the work
/// done on it, from the command tags the server answers with and the
/// [SqlSessionHints] of the statement.
///
/// The tag says what actually ran (`UPDATE 3`, `SET`, `LISTEN`...), so words
/// in `UPDATE ... SET`, literals, comments or identifiers don't count. It
/// can't tell `SET` from `SET LOCAL`, a temporary from a regular table or a
/// `set_config` call from any other `SELECT`, which the hints cover.
///
/// Inside a transaction block state is only pending: it is kept when the
/// block commits and dropped when it rolls back, as the server rolls it back
/// too. Session-level advisory locks are not transactional and count at once.
@internal
class SessionStateTracker {
  bool _dirty = false;
  bool _holdsLocks = false;

  var _inTransaction = false;
  var _pendingDirty = false;

  // `ROLLBACK` is also the tag of `ROLLBACK TO SAVEPOINT`, and of a `COMMIT`
  // of a failed transaction. Which one it was is told by the transaction
  // status of the `ReadyForQuery` that follows.
  var _rollbackSeen = false;

  /// Whether the session may have changed state that a reset would undo.
  bool get isDirty => _dirty;

  /// Whether a session-level advisory lock may be held.
  bool get mayHoldLocks => _holdsLocks;

  void clear() {
    _dirty = false;
    _holdsLocks = false;
    _pendingDirty = false;
    _rollbackSeen = false;
    _inTransaction = false;
  }

  /// A statement completed with the command [tag] (`UPDATE 3`, `SET`...).
  void commandComplete(String tag, SqlSessionHints hints) {
    if (_rollbackSeen && tag != 'ROLLBACK') {
      // More statements after it in the same exchange: don't try to follow
      // which transaction it ended, keep what is pending.
      _rollbackSeen = false;
      _commitPending();
    }
    switch (tag) {
      case 'BEGIN' || 'START TRANSACTION':
        _inTransaction = true;
        return;
      case 'COMMIT' || 'PREPARE TRANSACTION':
        _inTransaction = false;
        _commitPending();
        return;
      case 'ROLLBACK':
        _rollbackSeen = true;
        return;
      case 'SAVEPOINT' || 'RELEASE':
        return;
    }
    if (hints.sessionLock) {
      _dirty = true;
      _holdsLocks = true;
    }
    if (_changesSession(tag, hints)) {
      if (_inTransaction) {
        _pendingDirty = true;
      } else {
        _dirty = true;
      }
    }
  }

  /// The server is ready for a new query, in a transaction or not.
  void readyForQuery({required bool inTransaction}) {
    _inTransaction = inTransaction;
    if (_rollbackSeen) {
      _rollbackSeen = false;
      if (!inTransaction) {
        // A real rollback: the server undid what the block did.
        _pendingDirty = false;
      }
    }
    if (!inTransaction) {
      // Normally already settled by the COMMIT; if not, stay on the safe side.
      _commitPending();
    }
  }

  void _commitPending() {
    if (_pendingDirty) {
      _dirty = true;
      _pendingDirty = false;
    }
  }

  static bool _changesSession(String tag, SqlSessionHints hints) {
    if (hints.stateFunction) return true;
    switch (tag) {
      case 'SET':
        return hints.sessionSet;
      case 'LISTEN' || 'PREPARE' || 'LOAD':
        return true;
      case 'DECLARE CURSOR':
        return hints.hold;
    }
    if (hints.temp) {
      // `CREATE TEMP TABLE|VIEW|SEQUENCE ...`, or `SELECT ... INTO TEMP ...`.
      if (tag.startsWith('CREATE')) return true;
      if (tag.startsWith('SELECT') && hints.into) return true;
    }
    return false;
  }
}
