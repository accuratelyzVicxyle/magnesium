// mgfmt/doc - layout documents and the printer that fits them into a line width.
//
// The formatter does not print text directly. It builds a small tree that says
// where a line MAY break, and the printer decides which of those breaks are
// needed to stay inside the width (the algorithm of Wadler's "prettier
// printer", in the worklist form used by Prettier):
//
//   Text       literal text without line breaks
//   Pad        a space, unless the line is still empty or already ends in one
//   Verbatim   a block comment that spans lines, copied as it is
//   Line       a space, or a line break if the enclosing group is broken
//   Hard       ends the line (unless nothing was written on it yet); with `blank`,
//              one empty line follows. Empty lines come from nowhere else.
//   Row        a separator in a Fill where the author broke the line. If every row of
//              the Fill fits the width, the rows are kept (Row = Hard); if one does not,
//              the Fill is refilled from scratch (Row = Line).
//   Concat     its parts, one after the other
//   Group      printed on one line if it fits, otherwise all its Lines break
//   Fill       item, separator, item, ...: breaks a separator only when the next item does not fit
//   Indent     line breaks inside start 4 columns deeper
//   Align      line breaks inside start at the column where the Align began
//   Base       line breaks inside start where the current line starts (undoes Align)
//   Suffix     a trailing comment: held back and printed just before the next line break;
//              `col` is the column the author put it in and `gap` the blanks in front of
//              it, or `col` is -1 for "one space after the code"
//
// Names: DK (document kinds), Doc, doc_*, DocPrinter.
import "support";

enum DK { Text, Pad, Verbatim, Line, Hard, Row, Concat, Group, Fill, Indent, Align, Base, Suffix }

const DOC_INDENT = 4;

struct Doc {
    kind: i32,
    brk: bool, // contains a forced line break, so a Group around it cannot be flat
    blank: bool, // Hard: leave an empty line
    closing: bool, // Hard: the line break before a closing bracket, which ends an indented region
    text: *u8, // Text, Verbatim, Suffix
    len: i64,
    width: i64, // columns `text` takes
    col: i64, // Suffix: the column it had in the source, or -1
    gap: i64, // Suffix: the blanks it had in front of it
    kid: *Doc, // Group, Indent, Align, Base
    kids: **Doc, // Concat, Fill
    n: i64,
    cap: i64,
}

// ---------------------------------------------------------------- building

fn doc_new(kind: i32) *Doc {
    let d: *Doc = arena_alloc(sizeof(Doc));
    d.kind = kind;
    return d;
}

// Columns taken by `len` bytes of UTF-8 text: one per code point.
fn doc_text_width(p: *u8, len: i64) i64 {
    var w = 0;
    for i in 0..len {
        if p[i] & 0xc0 != 0x80 { w += 1; }
    }
    return w;
}

fn doc_has_newline(p: *u8, len: i64) bool {
    for i in 0..len {
        if p[i] == '\n' { return true; }
    }
    return false;
}

fn doc_text(p: *u8, len: i64) *Doc {
    let d = doc_new(DK.Text);
    d.text = p;
    d.len = len;
    d.width = doc_text_width(p, len);
    return d;
}

// Text from a string literal (or any string that outlives the document).
fn doc_lit(s: *u8) *Doc { return doc_text(s, strlen(s)); }

fn doc_verbatim(p: *u8, len: i64) *Doc {
    let d = doc_text(p, len);
    d.kind = DK.Verbatim;
    return d;
}

fn doc_suffix(p: *u8, len: i64, col: i64, gap: i64) *Doc {
    let d = doc_text(p, len);
    d.kind = DK.Suffix;
    d.col = col;
    d.gap = gap;
    return d;
}

fn doc_pad() *Doc { return doc_new(DK.Pad); }

fn doc_line() *Doc { return doc_new(DK.Line); }

fn doc_hard(blank: bool) *Doc {
    let d = doc_new(DK.Hard);
    d.blank = blank;
    return d;
}

fn doc_row() *Doc { return doc_new(DK.Row); }

// The line break in front of a closing bracket.
fn doc_hard_closing() *Doc {
    let d = doc_new(DK.Hard);
    d.closing = true;
    return d;
}

fn doc_list() *Doc { return doc_new(DK.Concat); }

fn doc_fill() *Doc { return doc_new(DK.Fill); }

// Append `kid` to a Concat or Fill. Null is ignored.
fn doc_add(d: *Doc, kid: *Doc) {
    if kid == null { return; }
    if d.n == d.cap {
        var cap = d.cap * 2;
        if cap == 0 { cap = 4; }
        let grown: **Doc = arena_alloc(cap * sizeof(*Doc));
        if d.n > 0 { mem_copy(grown as *u8, d.kids as *u8, d.n * sizeof(*Doc)); }
        d.kids = grown;
        d.cap = cap;
    }
    d.kids[d.n] = kid;
    d.n += 1;
}

fn doc_add_lit(d: *Doc, s: *u8) { doc_add(d, doc_lit(s)); }

fn doc_wrap(kind: i32, kid: *Doc) *Doc {
    let d = doc_new(kind);
    d.kid = kid;
    return d;
}

fn doc_group(kid: *Doc) *Doc { return doc_wrap(DK.Group, kid); }

fn doc_indent(kid: *Doc) *Doc { return doc_wrap(DK.Indent, kid); }

fn doc_align(kid: *Doc) *Doc { return doc_wrap(DK.Align, kid); }

fn doc_base(kid: *Doc) *Doc { return doc_wrap(DK.Base, kid); }

// Mark every node that contains a forced line break. Returns the mark of `d`.
fn doc_propagate(d: *Doc) bool {
    var brk = false;
    match d.kind {
        DK.Hard, DK.Row, DK.Verbatim => { brk = true; }
        DK.Concat, DK.Fill => {
            for i in 0..d.n {
                if doc_propagate(d.kids[i]) { brk = true; }
            }
        }
        DK.Group, DK.Indent, DK.Align, DK.Base => { brk = doc_propagate(d.kid); }
    }
    d.brk = brk;
    return brk;
}

// Width of `d` printed on one line, or -1 if it contains a forced line break.
fn doc_flat_width(d: *Doc) i64 {
    match d.kind {
        DK.Text => { return d.width; }
        DK.Line, DK.Pad => { return 1; }
        DK.Hard, DK.Row, DK.Verbatim => { return -1; }
        DK.Concat, DK.Fill => {
            var w = 0;
            for i in 0..d.n {
                let k = doc_flat_width(d.kids[i]);
                if k < 0 { return -1; }
                w += k;
            }
            return w;
        }
        DK.Group, DK.Indent, DK.Align, DK.Base => { return doc_flat_width(d.kid); }
    }
    return 0;
}

// Does `d` contain a place where a line may break?
fn doc_can_break(d: *Doc) bool {
    match d.kind {
        DK.Line, DK.Row => { return true; }
        DK.Concat, DK.Fill => {
            for i in 0..d.n {
                if doc_can_break(d.kids[i]) { return true; }
            }
        }
        DK.Group, DK.Indent, DK.Align, DK.Base => { return doc_can_break(d.kid); }
    }
    return false;
}

// ---------------------------------------------------------------- printing

const DOC_FLAT = 0;
const DOC_BREAK = 1;

struct DocCmd {
    ind: i64, // indentation for line breaks inside `doc`
    mode: i64, // DOC_FLAT or DOC_BREAK
    doc: *Doc,
    off: i64, // Fill: index of the first part still to print
}

// A line that ends in a trailing comment, remembered so comments on
// neighbouring lines can be put in one column.
struct DocCommentLine {
    at: i64, // offset in `out` of the space before the comment
    width: i64, // columns of code before the comment
    want: i64, // the column the comment had in the source, or -1 if it simply followed the code
    gap: i64, // the blanks it had in front of it in the source
}

struct DocPrinter {
    out: ByteBuf,
    width: i64, // maximum line width
    col: i64, // column where the next text goes
    line_ind: i64, // indentation of the current line
    at_start: bool, // nothing has been written on the current line yet
    tail_nl: i64, // line breaks at the end of the output so far (0 if the line has text)
    line_no: i64,
    remeasure: bool,
    widest: i64, // set by `measure`
    cmds: *DocCmd,
    ncmds: i64,
    cmds_cap: i64,
    fit: *DocCmd, // work stack of `fits`
    nfit: i64,
    fit_cap: i64,
    suffixes: **Doc,
    nsuffixes: i64,
    suffixes_cap: i64,
    clines: *DocCommentLine,
    nclines: i64,
    clines_cap: i64,
}

fn DocPrinter.push(self: *DocPrinter, ind: i64, mode: i64, doc: *Doc, off: i64) {
    if self.ncmds == self.cmds_cap {
        self.cmds_cap = self.cmds_cap * 2 + 64;
        self.cmds = realloc(self.cmds, self.cmds_cap * sizeof(DocCmd));
    }
    let c = &self.cmds[self.ncmds];
    c.ind = ind;
    c.mode = mode;
    c.doc = doc;
    c.off = off;
    self.ncmds += 1;
}

fn DocPrinter.fit_push(self: *DocPrinter, mode: i64, doc: *Doc, off: i64) {
    if self.nfit == self.fit_cap {
        self.fit_cap = self.fit_cap * 2 + 64;
        self.fit = realloc(self.fit, self.fit_cap * sizeof(DocCmd));
    }
    let c = &self.fit[self.nfit];
    c.ind = 0;
    c.mode = mode;
    c.doc = doc;
    c.off = off;
    self.nfit += 1;
}

// Does the content on the `fit` stack, followed by what is still queued in
// `cmds` (if `use_rest`), fit into `room` columns up to its first line break?
// With `must_flat` the content itself may not contain a broken group.
fn DocPrinter.fits(self: *DocPrinter, use_rest: bool, room: i64, must_flat: bool) bool {
    var left = room;
    var rest = self.ncmds;
    var flat_only = must_flat;
    while left >= 0 {
        if self.nfit == 0 {
            if !use_rest || rest == 0 { return true; }
            rest -= 1;
            let r = &self.cmds[rest];
            self.fit_push(r.mode, r.doc, r.off);
            flat_only = false;
            continue;
        }
        self.nfit -= 1;
        let mode = self.fit[self.nfit].mode;
        let d = self.fit[self.nfit].doc;
        let off = self.fit[self.nfit].off;
        match d.kind {
            DK.Text => { left -= d.width; }
            DK.Pad => { left -= 1; }
            DK.Concat, DK.Fill => {
                var i = d.n - 1;
                while i >= off {
                    self.fit_push(mode, d.kids[i], 0);
                    i -= 1;
                }
            }
            DK.Indent, DK.Align, DK.Base => { self.fit_push(mode, d.kid, 0); }
            DK.Group => {
                if flat_only && d.brk {
                    self.nfit = 0;
                    return false;
                }
                if d.brk { self.fit_push(DOC_BREAK, d.kid, 0); } else { self.fit_push(mode, d.kid, 0); }
            }
            DK.Line => {
                if mode == DOC_BREAK {
                    self.nfit = 0;
                    return true;
                }
                left -= 1;
            }
            DK.Hard, DK.Row, DK.Verbatim => {
                self.nfit = 0;
                return true;
            }
        }
    }
    self.nfit = 0;
    return false;
}

// Drop blanks at the end of the current line.
fn DocPrinter.trim(self: *DocPrinter) {
    while self.out.len > 0 && self.out.data[self.out.len - 1] == ' ' {
        self.out.len -= 1;
        self.col -= 1;
    }
}

// Write text that may contain line breaks (a block comment), exactly as it is.
fn DocPrinter.raw(self: *DocPrinter, p: *u8, len: i64) {
    var last = 0;
    for i in 0..len {
        if p[i] == '\n' {
            self.line_no += 1;
            last = i + 1;
        }
    }
    self.out.write(p, len);
    if last > 0 { self.col = doc_text_width(p + last, len - last); } else { self.col += doc_text_width(p, len); }
}

fn DocPrinter.begin_line(self: *DocPrinter) {
    if self.at_start {
        self.out.spaces(self.line_ind);
        self.col = self.line_ind;
        self.at_start = false;
        self.tail_nl = 0;
    }
}

fn DocPrinter.text(self: *DocPrinter, p: *u8, len: i64, width: i64) {
    if len == 0 { return; }
    self.begin_line();
    self.out.write(p, len);
    self.col += width;
}

// Print the comments that were waiting for the end of the line. Nothing can
// follow a `//` comment on its line, so a comment after one gets a line of
// its own, indented like the line that comes next (`next_ind`).
fn DocPrinter.flush_suffixes(self: *DocPrinter, next_ind: i64) {
    if self.nsuffixes == 0 { return; }
    for i in 0..self.nsuffixes {
        let s = self.suffixes[i];
        if i > 0 && self.suffixes[i - 1].text[1] == '/' {
            self.trim();
            self.out.put('\n');
            self.line_no += 1;
            self.out.spaces(next_ind);
            self.col = next_ind;
        } else if self.at_start {
            self.begin_line();
        } else {
            self.trim();
            if i == 0 {
                if self.nclines == self.clines_cap {
                    self.clines_cap = self.clines_cap * 2 + 64;
                    self.clines = realloc(self.clines, self.clines_cap * sizeof(DocCommentLine));
                }
                let c = &self.clines[self.nclines];
                c.at = self.out.len;
                c.width = self.col;
                c.want = s.col;
                c.gap = s.gap;
                self.nclines += 1;
            }
            self.out.put(' ');
            self.col += 1;
        }
        self.raw(s.text, s.len);
    }
    self.nsuffixes = 0;
}

// End the current line (unless it is still empty) and start one indented by `ind`.
fn DocPrinter.newline(self: *DocPrinter, ind: i64, blank: bool) {
    self.flush_suffixes(ind);
    if !self.at_start {
        self.trim();
        self.out.put('\n');
        self.line_no += 1;
        self.tail_nl = 1;
    }
    if blank && self.tail_nl < 2 {
        self.out.put('\n');
        self.line_no += 1;
        self.tail_nl = 2;
    }
    self.at_start = true;
    self.line_ind = ind;
    self.col = ind;
}

// The column reached after printing `d` on one line starting at column `cur`,
// where a forced line break inside `d` starts over at column `ind`. The
// widest line met on the way is recorded in `self.widest`.
fn DocPrinter.measure(self: *DocPrinter, d: *Doc, cur: i64, ind: i64) i64 {
    match d.kind {
        DK.Text => { return cur + d.width; }
        DK.Pad, DK.Line => { return cur + 1; }
        DK.Hard, DK.Row => {
            if cur > self.widest { self.widest = cur; }
            return ind;
        }
        DK.Verbatim => {
            var first = 0;
            while first < d.len && d.text[first] != '\n' { first += 1; }
            let w = cur + doc_text_width(d.text, first);
            if w > self.widest { self.widest = w; }
            var last = d.len;
            while last > 0 && d.text[last - 1] != '\n' { last -= 1; }
            return doc_text_width(d.text + last, d.len - last);
        }
        DK.Concat, DK.Fill => {
            var c = cur;
            for i in 0..d.n { c = self.measure(d.kids[i], c, ind); }
            return c;
        }
        DK.Group, DK.Indent, DK.Align, DK.Base => { return self.measure(d.kid, cur, ind); }
    }
    return cur;
}

// A Fill whose separators include Rows: keep the author's rows if each of them
// fits, otherwise forget them. Either way no Row is left afterwards.
fn DocPrinter.settle_rows(self: *DocPrinter, ind: i64, d: *Doc) {
    var has_rows = false;
    for i in 0..d.n {
        if d.kids[i].kind == DK.Row { has_rows = true; }
    }
    if !has_rows { return; }
    var keep = true;
    var cur = self.col;
    self.widest = 0;
    for i in 0..d.n + 1 {
        let last = i == d.n;
        if !last && (i % 2 == 0 || d.kids[i].kind == DK.Line) {
            cur = self.measure(d.kids[i], cur, ind);
            continue;
        }
        // a row ends here; the last one also needs room for what follows the Fill on its line
        if cur > self.widest { self.widest = cur; }
        if self.widest > self.width || (last && !self.fits(true, self.width - cur, false)) {
            keep = false;
            break;
        }
        cur = ind;
    }
    for i in 0..d.n {
        if d.kids[i].kind == DK.Row {
            if keep { d.kids[i].kind = DK.Hard; } else { d.kids[i].kind = DK.Line; }
        }
    }
}

fn DocPrinter.fill(self: *DocPrinter, ind: i64, mode: i64, d: *Doc, off: i64) {
    let count = d.n - off;
    if count <= 0 { return; }
    if off == 0 { self.settle_rows(ind, d); }
    let room = self.width - self.col;
    let content = d.kids[off];
    self.fit_push(DOC_FLAT, content, 0);
    let content_fits = self.fits(count == 1, room, true);
    if count == 1 {
        if content_fits { self.push(ind, DOC_FLAT, content, 0); } else { self.push(ind, DOC_BREAK, content, 0); }
        return;
    }
    let sep = d.kids[off + 1];
    if count == 2 {
        if content_fits {
            self.push(ind, DOC_FLAT, sep, 0);
            self.push(ind, DOC_FLAT, content, 0);
        } else {
            self.push(ind, DOC_BREAK, sep, 0);
            self.push(ind, DOC_BREAK, content, 0);
        }
        return;
    }
    // Does the next item fit on this line as well? `after` is the column
    // where the line stands once `content` is printed.
    let next = d.kids[off + 2];
    let after = self.measure(content, self.col, ind);
    self.fit_push(DOC_FLAT, next, 0);
    self.fit_push(DOC_FLAT, sep, 0);
    var stay = self.fits(count == 3, self.width - after, true);
    self.push(ind, mode, d, off + 2);
    // If not: would it fit on a line of its own? If it would not either, and
    // it would start in the first quarter of this line, moving it down gains
    // next to nothing: let it start here and break inside - provided it has
    // room to start at all.
    if !stay && content_fits && (after + 1 - ind) * 4 <= self.width - ind && doc_can_break(next) {
        self.fit_push(DOC_FLAT, next, 0);
        if !self.fits(count == 3, self.width - ind, true) {
            self.fit_push(DOC_BREAK, next, 0);
            self.fit_push(DOC_FLAT, sep, 0);
            stay = self.fits(false, self.width - after, false);
        }
    }
    if stay {
        self.push(ind, DOC_FLAT, sep, 0);
        self.push(ind, DOC_FLAT, content, 0);
    } else if content_fits {
        self.push(ind, DOC_BREAK, sep, 0);
        self.push(ind, DOC_FLAT, content, 0);
    } else {
        self.push(ind, DOC_BREAK, sep, 0);
        self.push(ind, DOC_BREAK, content, 0);
    }
}

// Where does the trailing comment of line `c` go? One blank after the code
// if that is how it was written. Otherwise the author chose a column: the
// comment stays there, except that it moves left with code that got shorter
// and right with code that grew into it.
fn doc_comment_column(c: *DocCommentLine) i64 {
    var col = c.width + 1;
    if c.want >= 0 {
        var t = c.want;
        if c.width + c.gap < t { t = c.width + c.gap; }
        if t > col { col = t; }
    }
    return col;
}

// Pad the trailing comments into their columns. Neighbouring comments that
// shared a column in the source still share one afterwards.
fn DocPrinter.align_comments(self: *DocPrinter) {
    var res: ByteBuf;
    var copied = 0;
    var i = 0;
    while i < self.nclines {
        var j = i + 1;
        let want = self.clines[i].want;
        var target = doc_comment_column(&self.clines[i]);
        while want >= 0 && j < self.nclines && self.clines[j].want == want {
            let t = doc_comment_column(&self.clines[j]);
            if t > target { target = t; }
            j += 1;
        }
        for k in i..j {
            let c = &self.clines[k];
            let pad = target - (c.width + 1);
            if pad > 0 {
                res.write(self.out.data + copied, c.at - copied);
                res.spaces(pad);
                copied = c.at;
            }
        }
        i = j;
    }
    if copied == 0 {
        res.release();
        return;
    }
    res.write(self.out.data + copied, self.out.len - copied);
    self.out.release();
    self.out = res;
}

// Lay out `root` in lines of at most `width` columns. The text is left in
// `self.out`, which the caller owns.
fn DocPrinter.print(self: *DocPrinter, root: *Doc, width: i64) {
    doc_propagate(root);
    self.width = width;
    self.out.clear();
    self.col = 0;
    self.line_ind = 0;
    self.at_start = true;
    self.tail_nl = 2; // as if blank lines came before: none are added at the top
    self.line_no = 0;
    self.remeasure = false;
    self.ncmds = 0;
    self.nsuffixes = 0;
    self.nclines = 0;
    self.push(0, DOC_BREAK, root, 0);
    while self.ncmds > 0 {
        self.ncmds -= 1;
        let ind = self.cmds[self.ncmds].ind;
        let mode = self.cmds[self.ncmds].mode;
        let d = self.cmds[self.ncmds].doc;
        let off = self.cmds[self.ncmds].off;
        match d.kind {
            DK.Text => { self.text(d.text, d.len, d.width); }
            DK.Pad => {
                if !self.at_start && self.out.data[self.out.len - 1] != ' ' { self.text(" ", 1, 1); }
            }
            DK.Verbatim => {
                self.begin_line();
                self.raw(d.text, d.len);
            }
            DK.Concat => {
                var i = d.n - 1;
                while i >= 0 {
                    self.push(ind, mode, d.kids[i], 0);
                    i -= 1;
                }
            }
            DK.Fill => { self.fill(ind, mode, d, off); }
            DK.Indent => { self.push(ind + DOC_INDENT, mode, d.kid, 0); }
            DK.Align => { self.push(self.col, mode, d.kid, 0); }
            DK.Base => { self.push(self.line_ind, mode, d.kid, 0); }
            DK.Group => {
                if mode == DOC_FLAT && !self.remeasure {
                    if d.brk { self.push(ind, DOC_BREAK, d.kid, 0); } else { self.push(ind, DOC_FLAT, d.kid, 0); }
                } else {
                    self.remeasure = false;
                    var flat = false;
                    if !d.brk {
                        self.fit_push(DOC_FLAT, d.kid, 0);
                        flat = self.fits(true, self.width - self.col, false);
                    }
                    if flat { self.push(ind, DOC_FLAT, d.kid, 0); } else { self.push(ind, DOC_BREAK, d.kid, 0); }
                }
            }
            DK.Line => {
                if mode == DOC_FLAT { self.text(" ", 1, 1); } else { self.newline(ind, false); }
            }
            DK.Hard, DK.Row => {
                // a comment pushed off the end of this line belongs to the region the bracket closes
                if d.closing { self.flush_suffixes(ind + DOC_INDENT); }
                self.newline(ind, d.blank);
                if mode == DOC_FLAT { self.remeasure = true; }
            }
            DK.Suffix => {
                if self.nsuffixes == self.suffixes_cap {
                    self.suffixes_cap = self.suffixes_cap * 2 + 16;
                    self.suffixes = realloc(self.suffixes, self.suffixes_cap * sizeof(*Doc));
                }
                self.suffixes[self.nsuffixes] = d;
                self.nsuffixes += 1;
            }
        }
    }
    self.flush_suffixes(0);
    if !self.at_start {
        self.trim();
        self.out.put('\n');
    }
    self.align_comments();
}

fn DocPrinter.release(self: *DocPrinter) {
    self.out.release();
    free(self.cmds);
    free(self.fit);
    free(self.suffixes);
    free(self.clines);
}
