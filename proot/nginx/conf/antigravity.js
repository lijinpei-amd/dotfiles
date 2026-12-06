let sse = false;
let depth = 0;
let quoted = false;
let escaped = false;
let parts = [];

function headers(r) {
    sse = false;
    depth = 0;
    quoted = false;
    escaped = false;
    parts = [];

    const contentType = (r.headersOut["Content-Type"] || "").toLowerCase();
    const contentEncoding = (r.headersOut["Content-Encoding"] || "").toLowerCase();
    if (r.status !== 200
        || !r.uri.endsWith(":streamGenerateContent")
        || r.args.alt !== "sse"
        || (contentEncoding && contentEncoding !== "identity")
        || (contentType && !contentType.includes("json"))) {
        return;
    }

    sse = true;
    r.headersOut["Content-Type"] = "text/event-stream";
    delete r.headersOut["Content-Length"];
}

function stream(r, chunk, flags) {
    if (!sse) {
        r.sendBuffer(chunk, flags);
        return;
    }

    // AMD sends successive JSON objects that can span nginx output buffers.
    let start = depth > 0 ? 0 : -1;
    for (let index = 0; index < chunk.length; index++) {
        const byte = chunk[index];
        if (quoted) {
            if (escaped) {
                escaped = false;
            } else if (byte === 92) { // Backslash
                escaped = true;
            } else if (byte === 34) { // Quote
                quoted = false;
            }
        } else if (byte === 34 && depth > 0) {
            quoted = true;
        } else if (byte === 123) { // Opening brace
            if (depth === 0) {
                start = index;
            }
            depth++;
        } else if (byte === 125 && depth > 0) { // Closing brace
            depth--;
            if (depth === 0) {
                parts.push(chunk.subarray(start, index + 1));
                const frame = Buffer.concat(parts).toString().replace(/[\r\n]/g, "");
                parts = [];
                start = -1;
                r.sendBuffer("data: " + frame + "\n\n", { flush: true });
            }
        }
    }

    if (depth > 0 && start >= 0 && start < chunk.length) {
        parts.push(Buffer.from(chunk.subarray(start)));
    }

    if (flags.last) {
        const error = depth === 0 ? "" : 'data: {"error":{"code":502,"message":"Incomplete Vertex stream"}}\n\n';
        parts = [];
        r.sendBuffer(error, flags);
    }
}

export default { headers, stream };
