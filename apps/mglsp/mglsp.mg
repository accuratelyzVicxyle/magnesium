// mglsp - a Language Server Protocol server for Magnesium, written in Magnesium.
//
//     mglsp [--compiler PATH] [--lib DIR]     speak LSP on stdin and stdout
//     mglsp --version | --help
//
// Build it with:  magnesium build apps/mglsp/mglsp.mg -o mglsp
//
// Features: diagnostics from the compiler, go to definition, hover, document
// and workspace symbols, completion, formatting (mgfmt), references and
// rename. docs/mglsp.md describes them and how to set up editors.
//
// The server reads one message at a time and answers it before it reads the
// next. Every message gets a fresh arena (mgfmt/support), which is emptied
// afterwards; only the open documents and the settings live on the heap.
// Diagnostics are produced when the editor has been quiet for a moment
// (LS_IDLE_MS), so typing is not slowed down by the compiler.
import "std/os";
import "../mgfmt/support";
import "../mgfmt/lexer";
import "../mgfmt/ast";
import "json";
import "syntax";
import "sema";
import "server";
import "features";
import "check";

const MGLSP_VERSION = "0.3.0";
const LS_IDLE_MS = 300;
const LS_ARENA_KEEP = 32 * 1024 * 1024; // arena memory kept between messages

// JSON-RPC error codes
const LS_PARSE_ERROR = -32700;
const LS_INVALID_REQUEST = -32600;
const LS_METHOD_NOT_FOUND = -32601;
const LS_INVALID_PARAMS = -32602;
const LS_SERVER_NOT_INITIALIZED = -32002;
const LS_REQUEST_FAILED = -32803;

var ls_initialized: bool;
var ls_shutdown: bool;
var ls_hierarchical: bool;
var ls_self: *u8; // argv[0]
var ls_opt_compiler: *u8;
var ls_opt_lib: *u8;

var mglsp_usage_text: [9]*u8 = [
    "mglsp - the Magnesium language server\n\n",
    "usage:\n",
    "  mglsp [--compiler PATH] [--lib DIR]   speak the Language Server Protocol on stdin/stdout\n",
    "  mglsp --version                       print the version\n\n",
    "The compiler is found with --compiler, $MGLSP_COMPILER, next to mglsp, or on $PATH;\n",
    "the library with --lib, $MAGNESIUM_LIB, or next to the compiler.\n",
    "An editor starts mglsp itself; see docs/mglsp.md.\n",
    "",
    "",
];

// Give back arena memory beyond LS_ARENA_KEEP after a big message.
fn ls_trim_arena() {
    arena_reset();
    var kept = 0;
    var c = arena_first;
    while c != null {
        kept += c.cap;
        if kept > LS_ARENA_KEEP && c.next != null {
            var rest = c.next;
            c.next = null;
            while rest != null {
                let next = rest.next;
                free(rest);
                rest = next;
            }
            break;
        }
        c = c.next;
    }
}

fn ls_add_root(path: *u8) {
    if path == null || !ls_is_dir(path) { return; }
    for i in 0..ls_nroots {
        if str_eq(ls_roots[i], path) { return; }
    }
    ls_roots = realloc(ls_roots, (ls_nroots + 1) * sizeof(*u8));
    ls_roots[ls_nroots] = ls_heap_dup(path, strlen(path));
    ls_nroots += 1;
}

// ---------------------------------------------------------------- lifecycle

fn ls_initialize(id: *Json, params: *Json) {
    let caps = json_get(params, "capabilities");
    // positions in UTF-8 if the client can count that way
    let encs = json_at(caps, "general", "positionEncodings");
    ls_utf16 = true;
    for i in 0..json_len(encs) {
        let e = json_str(json_item(encs, i));
        if e != null && str_eq(e, "utf-8") { ls_utf16 = false; }
    }
    ls_hierarchical = json_bool(json_get(json_at(caps, "textDocument", "documentSymbol"),
                                         "hierarchicalDocumentSymbolSupport"),
                                false);
    let folders = json_get(params, "workspaceFolders");
    for i in 0..json_len(folders) { ls_add_root(ls_uri_to_path(json_str(json_get(json_item(folders, i), "uri")))); }
    if ls_nroots == 0 {
        var root = ls_uri_to_path(json_str(json_get(params, "rootUri")));
        if root == null {
            let rp = json_str(json_get(params, "rootPath"));
            if rp != null && rp[0] == '/' { root = ls_abs_path(rp); }
        }
        ls_add_root(root);
    }
    let opts = json_get(params, "initializationOptions");
    var compiler = json_str(json_get(opts, "compiler"));
    var lib = json_str(json_get(opts, "libDir"));
    if compiler == null || compiler[0] == 0 { compiler = ls_opt_compiler; }
    if lib == null || lib[0] == 0 { lib = ls_opt_lib; }
    ls_setup_tools(ls_self, compiler, lib);
    ls_initialized = true;

    ls_begin_response(id);
    ls_w.obj();
    ls_w.key("capabilities");
    ls_w.obj();
    if ls_utf16 { ls_w.kstr("positionEncoding", "utf-16"); } else { ls_w.kstr("positionEncoding", "utf-8"); }
    ls_w.key("textDocumentSync");
    ls_w.obj();
    ls_w.kbool("openClose", true);
    ls_w.kint("change", 1); // full text
    ls_w.key("save");
    ls_w.obj();
    ls_w.kbool("includeText", false);
    ls_w.end();
    ls_w.end();
    ls_w.kbool("hoverProvider", true);
    ls_w.kbool("definitionProvider", true);
    ls_w.kbool("referencesProvider", true);
    ls_w.kbool("documentSymbolProvider", true);
    ls_w.kbool("workspaceSymbolProvider", true);
    ls_w.kbool("documentFormattingProvider", true);
    ls_w.key("completionProvider");
    ls_w.obj();
    ls_w.key("triggerCharacters");
    ls_w.arr();
    ls_w.str(".");
    ls_w.str("\"");
    ls_w.str("/");
    ls_w.end_arr();
    ls_w.end();
    ls_w.key("signatureHelpProvider");
    ls_w.obj();
    ls_w.key("triggerCharacters");
    ls_w.arr();
    ls_w.str("(");
    ls_w.str(",");
    ls_w.end_arr();
    ls_w.end();
    ls_w.key("renameProvider");
    ls_w.obj();
    ls_w.kbool("prepareProvider", true);
    ls_w.end();
    ls_w.end();
    ls_w.key("serverInfo");
    ls_w.obj();
    ls_w.kstr("name", "mglsp");
    ls_w.kstr("version", MGLSP_VERSION);
    ls_w.end();
    ls_w.end();
    ls_end_response();

    if ls_compiler == null {
        ls_log(2,
               "mglsp: no magnesium compiler found (set initializationOptions.compiler, MGLSP_COMPILER or PATH); no diagnostics");
    }
    if ls_lib_dir == null {
        ls_log(2,
               "mglsp: the Magnesium library (lib/std) was not found (set MAGNESIUM_LIB); imports of std modules are not followed");
    }
}

// ---------------------------------------------------------------- documents

fn ls_text_param(params: *Json) *LsDoc { return ls_doc_find(json_str(json_at(params, "textDocument", "uri"))); }

fn ls_did_open(params: *Json) {
    let td = json_get(params, "textDocument");
    let uri = json_str(json_get(td, "uri"));
    let text = json_get(td, "text");
    if uri == null || text == null || text.kind != JK.Str { return; }
    ls_doc_open(uri, text.str, text.slen, json_int(json_get(td, "version"), 0));
}

// Apply one change of didChange: the whole text, or a range replaced (which
// clients may send although the server asked for whole texts).
fn ls_apply_change(d: *LsDoc, change: *Json) {
    let text = json_get(change, "text");
    if text == null || text.kind != JK.Str { return; }
    let range = json_get(change, "range");
    if range == null {
        ls_doc_set_text(d, text.str, text.slen);
        return;
    }
    let f = ls_file_from_text(d.uri, d.text, d.len);
    let s = json_get(range, "start");
    let e = json_get(range, "end");
    var a = ls_offset(f, json_int(json_get(s, "line"), 0), json_int(json_get(s, "character"), 0));
    var b = ls_offset(f, json_int(json_get(e, "line"), 0), json_int(json_get(e, "character"), 0));
    if b < a { b = a; }
    var nb: ByteBuf;
    nb.write(d.text, a);
    nb.write(text.str, text.slen);
    nb.write(d.text + b, d.len - b);
    ls_doc_set_text(d, nb.data, nb.len);
    nb.release();
}

fn ls_did_change(params: *Json) {
    let d = ls_text_param(params);
    if d == null { return; }
    let changes = json_get(params, "contentChanges");
    for i in 0..json_len(changes) { ls_apply_change(d, json_item(changes, i)); }
    d.version = json_int(json_at(params, "textDocument", "version"), d.version);
}

fn ls_did_close(params: *Json) {
    let uri = json_str(json_at(params, "textDocument", "uri"));
    if uri == null || ls_doc_find(uri) == null { return; }
    let copy = ls_dup(uri);
    ls_doc_close(uri);
    ls_clear_diagnostics(copy);
}

fn ls_did_save(params: *Json) {
    let d = ls_text_param(params);
    if d == null { return; }
    let text = json_get(params, "text");
    if text != null && text.kind == JK.Str { ls_doc_set_text(d, text.str, text.slen); }
    ls_doc_stat(d); // a new file may have been created
    d.dirty = true;
    // other open documents may import this one
    for i in 0..ls_ndocs { ls_docs[i].dirty = true; }
}

// ---------------------------------------------------------------- requests

// The document a request is about, with its program; null (and an error
// response) if it is not open.
fn ls_request_doc(id: *Json, params: *Json, prog: **LsProg) *LsFile {
    let d = ls_text_param(params);
    if d == null {
        ls_respond_error(id, LS_INVALID_PARAMS, "the document is not open");
        return null;
    }
    let f = ls_doc_file(d);
    *prog = ls_program_for(f);
    return f;
}

fn ls_handle_request(id: *Json, method: *u8, params: *Json) {
    if str_eq(method, "initialize") {
        ls_initialize(id, params);
        return;
    }
    if !ls_initialized {
        ls_respond_error(id, LS_SERVER_NOT_INITIALIZED, "the server is not initialized");
        return;
    }
    if ls_shutdown {
        ls_respond_error(id, LS_INVALID_REQUEST, "the server is shutting down");
        return;
    }
    if str_eq(method, "shutdown") {
        ls_shutdown = true;
        ls_respond_null(id);
        return;
    }
    if str_eq(method, "workspace/symbol") {
        var q = json_str(json_get(params, "query"));
        if q == null { q = ""; }
        ls_begin_response(id);
        ls_workspace_symbols(q);
        ls_end_response();
        return;
    }
    let is_doc_request = str_eq(method, "textDocument/definition") || str_eq(method, "textDocument/hover") ||
                         str_eq(method, "textDocument/documentSymbol") || str_eq(method, "textDocument/completion") ||
                         str_eq(method, "textDocument/references") || str_eq(method, "textDocument/rename") ||
                         str_eq(method, "textDocument/prepareRename") || str_eq(method, "textDocument/formatting") ||
                         str_eq(method, "textDocument/signatureHelp");
    if !is_doc_request {
        ls_respond_error(id, LS_METHOD_NOT_FOUND, ls_cat("unknown method ", method));
        return;
    }
    if str_eq(method, "textDocument/formatting") {
        let d = ls_text_param(params);
        if d == null {
            ls_respond_error(id, LS_INVALID_PARAMS, "the document is not open");
            return;
        }
        ls_begin_response(id);
        ls_format(d);
        ls_end_response();
        return;
    }
    var prog: *LsProg = null;
    let f = ls_request_doc(id, params, &prog);
    if f == null { return; }
    if str_eq(method, "textDocument/documentSymbol") {
        ls_begin_response(id);
        ls_document_symbols(f, ls_hierarchical);
        ls_end_response();
        return;
    }
    let off = ls_param_offset(f, params);
    if str_eq(method, "textDocument/rename") {
        // the edit is built first; an error has to be sent instead of it
        ls_begin_response(id);
        let mark = ls_w.out.len;
        let err = ls_rename(prog, f, off, json_str(json_get(params, "newName")));
        if err != null {
            ls_w.out.len = mark;
            ls_respond_error(id, LS_REQUEST_FAILED, err);
            return;
        }
        ls_end_response();
        return;
    }
    ls_begin_response(id);
    if str_eq(method, "textDocument/definition") {
        ls_definition(prog, f, off);
    } else if str_eq(method, "textDocument/hover") {
        ls_hover(prog, f, off);
    } else if str_eq(method, "textDocument/completion") {
        ls_completion(prog, f, off);
    } else if str_eq(method, "textDocument/prepareRename") {
        ls_prepare_rename(prog, f, off);
    } else if str_eq(method, "textDocument/signatureHelp") {
        ls_signature_help(prog, f, off);
    } else {
        ls_references(prog, f, off, json_bool(json_at(params, "context", "includeDeclaration"), true));
    }
    ls_end_response();
}

fn ls_handle_notification(method: *u8, params: *Json) {
    if str_eq(method, "exit") {
        ls_remove_tmp_dir();
        if ls_shutdown { sys_exit(0); }
        sys_exit(1);
    }
    if !ls_initialized { return; }
    if str_eq(method, "textDocument/didOpen") {
        ls_did_open(params);
    } else if str_eq(method, "textDocument/didChange") {
        ls_did_change(params);
    } else if str_eq(method, "textDocument/didClose") {
        ls_did_close(params);
    } else if str_eq(method, "textDocument/didSave") {
        ls_did_save(params);
    } else if str_eq(method, "workspace/didChangeWorkspaceFolders") {
        let added = json_at(params, "event", "added");
        for i in 0..json_len(added) { ls_add_root(ls_uri_to_path(json_str(json_get(json_item(added, i), "uri")))); }
    }
    // everything else ($/cancelRequest, initialized, ...) needs nothing
}

fn ls_handle_message() {
    let msg = json_parse(ls_body.data, ls_body.len);
    if msg == null || msg.kind != JK.Obj {
        ls_respond_error(null, LS_PARSE_ERROR, "the message is not valid JSON");
        return;
    }
    let method = json_str(json_get(msg, "method"));
    let id = json_get(msg, "id");
    let params = json_get(msg, "params");
    if method == null {
        if id == null { ls_respond_error(null, LS_INVALID_REQUEST, "a message needs a method"); }
        return; // a response to a request of ours (none are sent)
    }
    if id != null && (id.kind == JK.Num || id.kind == JK.Str) {
        ls_handle_request(id, method, params);
    } else if id != null && id.kind != JK.Null {
        ls_respond_error(null, LS_INVALID_REQUEST, "the request id must be a number or a string");
    } else {
        ls_handle_notification(method, params);
    }
}

// Check the documents that changed while the editor was quiet.
fn ls_idle() {
    for i in 0..ls_ndocs {
        if !ls_docs[i].dirty { continue; }
        arena_reset();
        ls_sema_reset();
        ls_check_doc(ls_docs[i]);
        if ls_input_ready(0) { return; } // the editor has more to say first
    }
}

fn ls_any_dirty() bool {
    for i in 0..ls_ndocs {
        if ls_docs[i].dirty { return true; }
    }
    return false;
}

fn main(argc: i64, argv: **u8) i64 {
    os_init(argc, argv);
    os_ignore_signal(OS_SIGPIPE, true);
    ls_self = argv[0];
    ls_text_lookup = ls_doc_text_for;
    var i = 1;
    while i < argc {
        let a = argv[i];
        if str_eq(a, "--version") {
            println("mglsp ", MGLSP_VERSION);
            return 0;
        } else if str_eq(a, "-h") || str_eq(a, "--help") {
            for k in 0..9 { print(mglsp_usage_text[k]); }
            return 0;
        } else if str_eq(a, "--compiler") && i + 1 < argc {
            i += 1;
            ls_opt_compiler = argv[i];
        } else if str_eq(a, "--lib") && i + 1 < argc {
            i += 1;
            ls_opt_lib = argv[i];
        } else if str_eq(a, "--stdio") {
            // what some clients pass; stdio is the only transport
        } else {
            eprint("mglsp: unknown option ");
            eprint(a);
            eprint(" (see mglsp --help)\n");
            return 2;
        }
        i += 1;
    }
    ls_setup_tools(ls_self, ls_opt_compiler, ls_opt_lib);
    loop {
        if ls_any_dirty() && !ls_input_ready(LS_IDLE_MS) {
            ls_idle();
            continue;
        }
        if !ls_read_message() { break; }
        arena_reset();
        ls_sema_reset();
        if ls_body.len > 0 { ls_handle_message(); }
        if ls_body.cap > 4 * 1024 * 1024 { ls_body.release(); }
        ls_trim_arena();
        if ls_out_failed { break; }
    }
    ls_remove_tmp_dir();
    if ls_shutdown { return 0; }
    return 1;
}
