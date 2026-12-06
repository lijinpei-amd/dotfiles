const dvue = {
    'gpt-6-astra': 'dvue-aoai-006-gpt-6-astra',
    'gpt-6.1-sol': 'dvue-aoai-006-gpt-6.1-sol',
    'gpt-6-sol': 'dvue-aoai-006-gpt-6-sol',
    'gpt-6-luna': 'dvue-aoai-006-gpt-6-luna',
    'gpt-5.6-terra': 'dvue-aoai-001-gpt-5.6-terra',
    'gpt-5.6-luna': 'dvue-aoai-001-gpt-5.6-luna',
};

const pdue = {
    'gpt-6-astra': 'pdue-aoai-009-gpt-6-astra',
    'gpt-6.1-sol': 'pdue-aoai-009-gpt-6.1-sol',
    'gpt-6-sol': 'pdue-aoai-009-gpt-6-sol',
    'gpt-6-luna': 'pdue-aoai-009-gpt-6-luna',
    'gpt-5.6-terra': 'dvue-aoai-001-gpt-5.6-terra',
    'gpt-5.6-luna': 'dvue-aoai-001-gpt-5.6-luna',
};

function reject(r, status, message) {
    r.headersOut['Content-Type'] = 'application/json';
    r.return(status, JSON.stringify({error: {message}}));
}

async function rewrite(r) {
    if (r.method !== 'POST') {
        if (r.method !== 'GET' && r.method !== 'HEAD' && r.method !== 'OPTIONS') {
            r.rawVariables.amd_request_body = Buffer.from(await r.readRequestArrayBuffer());
        }
        return;
    }

    const encoding = r.headersIn['Content-Encoding'];
    if (encoding && encoding.toLowerCase() !== 'identity') {
        reject(r, 415, 'Send an uncompressed request body to this model proxy.');
        return;
    }

    const body = Buffer.from(await r.readRequestArrayBuffer());
    let payload;
    try {
        payload = JSON.parse(body.toString('utf8'));
    } catch (error) {
        reject(r, 400, 'The request body must be valid JSON.');
        return;
    }

    if (!payload || Array.isArray(payload) || typeof payload !== 'object'
        || typeof payload.model !== 'string' || payload.model.length === 0) {
        reject(r, 400, 'The request must contain a nonempty model string.');
        return;
    }

    const instances = r.variables.pin_group === 'pdue' ? pdue : dvue;
    if (Object.prototype.hasOwnProperty.call(instances, payload.model)) {
        payload.model = instances[payload.model];
        r.variables.amd_request_body = JSON.stringify(payload);
    } else {
        r.rawVariables.amd_request_body = body;
    }
}

export default {rewrite};
