// The Magnesium extension's code: it starts mglsp, the Magnesium language server
// (apps/mglsp), for .mg files and connects VS Code to it with the
// vscode-languageclient library. Syntax highlighting, comments and brackets work
// without it (they are declared in package.json).
//
// Settings (see package.json): magnesium.server.enable, magnesium.server.path,
// magnesium.server.args, magnesium.compiler.path, magnesium.libDir, and
// magnesium.trace.server for a log of the messages.
"use strict";

const vscode = require("vscode");

let client = null;

function startClient(context) {
    const config = vscode.workspace.getConfiguration("magnesium");
    if (!config.get("server.enable", true)) {
        return;
    }
    let lc;
    try {
        lc = require("vscode-languageclient/node");
    } catch (e) {
        vscode.window.showWarningMessage(
            "Magnesium: the language client library is missing. Run `npm install` in the extension's " +
            "directory (editors/vscode) and reload the window to get diagnostics, completion and navigation.");
        return;
    }
    const serverOptions = {
        command: config.get("server.path") || "mglsp",
        args: config.get("server.args") || [],
    };
    const initializationOptions = {};
    const compiler = config.get("compiler.path");
    const libDir = config.get("libDir");
    if (compiler) {
        initializationOptions.compiler = compiler;
    }
    if (libDir) {
        initializationOptions.libDir = libDir;
    }
    const clientOptions = {
        documentSelector: [
            { scheme: "file", language: "magnesium" },
            { scheme: "untitled", language: "magnesium" },
        ],
        initializationOptions,
    };
    client = new lc.LanguageClient("magnesium", "Magnesium Language Server", serverOptions, clientOptions);
    client.start().catch((err) => {
        vscode.window.showErrorMessage(
            "Magnesium: cannot start the language server `" + serverOptions.command + "` (" + err.message +
            "). Build it with `./magnesium build apps/mglsp/mglsp.mg -o mglsp` and set magnesium.server.path.");
        client = null;
    });
}

async function stopClient() {
    if (client) {
        const c = client;
        client = null;
        await c.stop();
    }
}

function activate(context) {
    context.subscriptions.push(
        vscode.commands.registerCommand("magnesium.restartServer", async () => {
            await stopClient();
            startClient(context);
        }),
        vscode.workspace.onDidChangeConfiguration(async (e) => {
            if (e.affectsConfiguration("magnesium.server") || e.affectsConfiguration("magnesium.compiler") ||
                e.affectsConfiguration("magnesium.libDir")) {
                await stopClient();
                startClient(context);
            }
        }));
    startClient(context);
}

function deactivate() {
    return stopClient();
}

module.exports = { activate, deactivate };
