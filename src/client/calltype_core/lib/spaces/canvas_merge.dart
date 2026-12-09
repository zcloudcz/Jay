// ---------------------------------------------------------------------------
// canvas_merge.dart - line-based three-way merge for the canvas editor
// ---------------------------------------------------------------------------
// Contract: arch-canvas-search-ask.md section 1.2, decision D18 (optimistic
// version check plus a client-side three-way merge instead of a CRDT).
//
// WHY line based and conservative: a canvas is a short Markdown document
// edited rarely. Two edits on different lines merge; edits that touch the
// same or ADJACENT lines (no unchanged line between them) are a conflict,
// as in `git merge`. A merge that guesses wrong would overwrite a member's
// words silently, which AC-F3 forbids; a conflict only costs a review.
// ---------------------------------------------------------------------------

class CanvasMergeResult {
  const CanvasMergeResult.clean(String this.text) : conflict = false;
  const CanvasMergeResult.conflict() : text = null, conflict = true;

  /// The merged text; null on a conflict.
  final String? text;
  final bool conflict;
}

/// Largest LCS table (cells) the merge computes after trimming the common
/// prefix and suffix. Beyond it the merge reports a conflict instead of
/// spending memory: two scattered rewrites of a huge canvas are rare, and a
/// conflict is always safe.
const _maxLcsCells = 4000000;

/// Merges [ours] and [theirs], both edited from [base], line by line.
CanvasMergeResult mergeCanvasText(String base, String ours, String theirs) {
  if (ours == theirs) return CanvasMergeResult.clean(ours);
  if (ours == base) return CanvasMergeResult.clean(theirs);
  if (theirs == base) return CanvasMergeResult.clean(ours);
  final b = base.split('\n');
  final o = ours.split('\n');
  final t = theirs.split('\n');
  final mo = _matches(b, o);
  final mt = _matches(b, t);
  if (mo == null || mt == null) return const CanvasMergeResult.conflict();

  final out = <String>[];
  var i = 0, a = 0, c = 0;
  while (true) {
    if (i < b.length &&
        a < o.length &&
        c < t.length &&
        mo[i] == a &&
        mt[i] == c) {
      out.add(b[i]);
      i++;
      a++;
      c++;
      continue;
    }
    // The next base line that is kept by BOTH sides ends this chunk.
    var k = i;
    while (k < b.length && (mo[k] < 0 || mt[k] < 0)) {
      k++;
    }
    final oEnd = k < b.length ? mo[k] : o.length;
    final tEnd = k < b.length ? mt[k] : t.length;
    final bChunk = b.sublist(i, k);
    final oChunk = o.sublist(a, oEnd);
    final tChunk = t.sublist(c, tEnd);
    if (_same(oChunk, bChunk)) {
      out.addAll(tChunk);
    } else if (_same(tChunk, bChunk) || _same(oChunk, tChunk)) {
      out.addAll(oChunk);
    } else {
      return const CanvasMergeResult.conflict();
    }
    i = k;
    a = oEnd;
    c = tEnd;
    if (k >= b.length) break;
  }
  return CanvasMergeResult.clean(out.join('\n'));
}

bool _same(List<String> x, List<String> y) {
  if (x.length != y.length) return false;
  for (var i = 0; i < x.length; i++) {
    if (x[i] != y[i]) return false;
  }
  return true;
}

/// For every line of [base], the index of the matched line in [other] (a
/// longest common subsequence), or -1. Null when the table would be too
/// large.
List<int>? _matches(List<String> base, List<String> other) {
  final m = List<int>.filled(base.length, -1);
  var pre = 0;
  while (pre < base.length && pre < other.length && base[pre] == other[pre]) {
    m[pre] = pre;
    pre++;
  }
  var suf = 0;
  while (suf < base.length - pre &&
      suf < other.length - pre &&
      base[base.length - 1 - suf] == other[other.length - 1 - suf]) {
    m[base.length - 1 - suf] = other.length - 1 - suf;
    suf++;
  }
  final n = base.length - pre - suf;
  final k = other.length - pre - suf;
  if (n == 0 || k == 0) return m;
  if (n * k > _maxLcsCells) return null;
  // Classic LCS table over the middle part, filled from the end.
  final w = k + 1;
  final table = List<int>.filled((n + 1) * w, 0);
  for (var x = n - 1; x >= 0; x--) {
    for (var y = k - 1; y >= 0; y--) {
      table[x * w + y] = base[pre + x] == other[pre + y]
          ? table[(x + 1) * w + y + 1] + 1
          : (table[(x + 1) * w + y] >= table[x * w + y + 1]
                ? table[(x + 1) * w + y]
                : table[x * w + y + 1]);
    }
  }
  var x = 0, y = 0;
  while (x < n && y < k) {
    if (base[pre + x] == other[pre + y]) {
      m[pre + x] = pre + y;
      x++;
      y++;
    } else if (table[(x + 1) * w + y] >= table[x * w + y + 1]) {
      x++;
    } else {
      y++;
    }
  }
  return m;
}
