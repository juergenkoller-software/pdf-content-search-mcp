# PDF Content Search MCP Server

[![Swift](https://img.shields.io/badge/Swift-5.9+-orange.svg)](https://swift.org)
[![Platform](https://img.shields.io/badge/platform-macOS%2014%2B-blue.svg)](https://apple.com/macos)
[![License](https://img.shields.io/badge/license-MIT-green.svg)](LICENSE)
[![MCP](https://img.shields.io/badge/protocol-MCP-purple.svg)](https://modelcontextprotocol.io)
[![juergenkoller-software/pdf-content-search-mcp MCP server](https://glama.ai/mcp/servers/juergenkoller-software/pdf-content-search-mcp/badges/score.svg)](https://glama.ai/mcp/servers/juergenkoller-software/pdf-content-search-mcp)

**Full-text search with OCR across PDFs, scans, images and Apple Mail, for Claude, Cursor, and any MCP client.**

This is the official [Model Context Protocol](https://modelcontextprotocol.io) bridge for [**PDF Content Search**](https://store.juergenkoller.software/en/apps/pdf-content-search?mtm_source=mcp&mtm_medium=agent&mtm_campaign=pcs-mcp&mtm_content=github-readme) — a native macOS app that searches PDFs, scans, images and Apple Mail including attachments, entirely local on your Mac, with results in under a second.

> **You need the PDF Content Search app installed and running.** This MCP server is a stdio→HTTP bridge — the index, OCR engine, and search live in the app. Get PDF Content Search at [store.juergenkoller.software/apps/pdf-content-search](https://store.juergenkoller.software/en/apps/pdf-content-search?mtm_source=mcp&mtm_medium=agent&mtm_campaign=pcs-mcp&mtm_content=github-readme).

---

## What you can do

> "Claude, find every invoice from Telekom in 2024 across all my PDFs and list amount + date."
>
> "Cursor, search 'data processing agreement' across my contracts folder, return the matching PDF + page number."

The app exposes search, filter, OCR, indexing, mail, and document-metadata tools through MCP. Your AI assistant gets the hits with the matching passage. Works with Claude Desktop, Claude Code, Codex CLI, VS Code and Cursor. The full tool list is announced by the server on `tools/list` after `initialize`.

The MCP and REST interfaces are off by default and listen on 127.0.0.1 only.

---

## Installation

### Claude Desktop: one file

Download `pdf-content-search-1.1.0.mcpb` from the [latest release](https://github.com/juergenkoller-software/pdf-content-search-mcp/releases/latest) and open it with Claude Desktop. It asks for the API token, which you find in the app under **Settings → Integrations**. The bundled program runs on Apple Silicon and Intel Macs, is signed and notarized by Apple.

In the app, switch on the REST API server under **Settings → Integrations** and choose at least one folder to search. Both have to be done in the app once.

### Prerequisites

1. **macOS 14 (Sonoma) or later**
2. **PDF Content Search app installed and running** — [get it here](https://store.juergenkoller.software/en/apps/pdf-content-search?mtm_source=mcp&mtm_medium=agent&mtm_campaign=pcs-mcp&mtm_content=github-readme) (personal: EUR 89.99 one-time purchase, 30-day free trial; business: EUR 149 net per seat and year)
3. **Swift 5.9+** (Xcode 15+) if building from source

### Build from source

```bash
git clone https://github.com/juergenkoller-software/pdf-content-search-mcp.git
cd pdf-content-search-mcp
swift build -c release
# Binary: .build/release/pdf-content-search-mcp
```

Universal binary (for shipping inside the app bundle):

```bash
swift build -c release --arch arm64 --arch x86_64
```

### Already inside the app

If you have PDF Content Search installed, the bridge ships inside the app bundle at `Contents/Resources/pdf-content-search-mcp`. Use the "**Set up Claude Desktop**" button in the app to auto-configure Claude Desktop with the right path and token — that's the recommended path for end users.

This repo is the **source code** for that bundled bridge, kept open so you can audit it, fork it, or run it under your own sandbox.

---

## Configuration

### Claude Desktop

```json
{
  "mcpServers": {
    "pdf-content-search": {
      "command": "/path/to/pdf-content-search-mcp",
      "env": {
        "PDF_CS_TOKEN": "your-token-here",
        "PDF_CS_PORT": "44477"
      }
    }
  }
}
```

Get `PDF_CS_TOKEN` from **PDF Content Search → Settings → Integrations**, or use the in-app "Set up Claude Desktop" button.

### Claude Code

```bash
claude mcp add pdf-content-search /path/to/pdf-content-search-mcp \
  --env PDF_CS_PORT=44477 \
  --env PDF_CS_TOKEN=your-token-here
```

### Cursor / other MCP clients

Same pattern — stdio MCP server.

---

## Environment variables

| Variable | Default | Description |
|---|---|---|
| `PDF_CS_TOKEN` | _(none)_ | Bearer token matching the app's API Server token (required for tool calls) |
| `PDF_CS_PORT` | `44477` | Port of the app's API server |
| `PDF_CS_HOST` | `127.0.0.1` | Host to reach the app |

---

## Protocol behavior

- Newline-delimited JSON on stdin/stdout (MCP stdio transport).
- Each line is POSTed to the app's `/mcp` endpoint verbatim.
- The `Mcp-Session-Id` header from `initialize` is cached and sent with every subsequent request. If the app restarts, the handshake is replayed and the request retried.
- While the app is not running, `initialize`, `tools/list` and `ping` are answered from a built-in tool list, so clients can start before the app. Tool calls fail with a clear message until the app is up, then work without reconnecting.
- Without `PDF_CS_TOKEN` the bridge only lists tools and never contacts the app.
- If the configured port does not answer, 44477, 44478 and 44479 are tried.
- Notifications (requests without `id`) expect HTTP 202 and produce no stdout.
- Transport errors are turned into JSON-RPC error responses (code `-32000` "Cannot reach PDF Content Search") so the client surfaces a meaningful message instead of hanging.
- HTTP 401 → JSON-RPC error `-32001` with a hint to rerun the setup.
- Known issue in 1.1.0: if the token is wrong from the start, the message is "Cannot reach PDF Content Search" as well. If the app is running and the API server is on, copy the token again with the **Copy** button in the app; the field itself only shows dots.

---

## How it works

```
┌────────────────┐  JSON-RPC stdio   ┌────────────────┐  HTTP+Bearer   ┌────────────────────┐
│  Claude/Cursor │ ───────────────►  │ pdfcs-mcp      │ ─────────────► │ PDF Content Search │
│  (MCP client)  │ ◄───────────────  │   (this repo)  │ ◄───────────── │  (port 44477)      │
└────────────────┘                   └────────────────┘                └────────────────────┘
```

PDF Content Search owns the index (full-text + OCR + extracted metadata), the Apple Mail index, the sync with the scanner app, and the search engine. This bridge keeps the stdio MCP transport open-source so you can audit the wire format independently.

---

## About PDF Content Search

PDF Content Search replaces complex folder structures with lightning-fast full-text search. Highlights:

- **Personal or business** — personal licence as a one-time purchase (EUR 89.99, no subscription), business licence EUR 149 net per seat and year: [juergenkoller.software/en/business.html](https://juergenkoller.software/en/business.html)
- **Full-text search** across PDFs, images and text files, results in under a second even with thousands of files
- **OCR text recognition** — makes scans and images searchable, locally on your Mac
- **Apple Mail search** — subject, body and the content of PDF and image attachments
- **Free scanner app PDF. Scanner.** for iPhone, iPad and Android — scans arrive encrypted on your Mac; optional AI file-name suggestions in the scanner app. The Mac app itself does not use AI.
- **Filters** — date, file type and size
- **MCP server** (this repo) + REST API
- **Made for law firms, planning offices, agencies, consultancies and medical practices** — anyone with lots of documents

→ **[Get PDF Content Search at store.juergenkoller.software](https://store.juergenkoller.software/en/apps/pdf-content-search?mtm_source=mcp&mtm_medium=agent&mtm_campaign=pcs-mcp&mtm_content=github-readme)** · [Product page](https://juergenkoller.software/en/pdf-content-search/?mtm_source=mcp&mtm_medium=agent&mtm_campaign=pcs-mcp&mtm_content=github-readme)

---

## License

MIT — see [LICENSE](LICENSE). Bridge open source; the PDF Content Search app is commercial.

## Issues & support

- **Bridge bugs:** [open an issue](https://github.com/juergenkoller-software/pdf-content-search-mcp/issues)
- **App support:** [support@juergenkoller.software](mailto:support@juergenkoller.software)

Built by [Jürgen Koller Software GmbH](https://juergenkoller.software).
