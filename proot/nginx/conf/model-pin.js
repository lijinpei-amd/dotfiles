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

const deploymentPrefixes = {
    dvue: ['dvue-aoai-006', 'dvue-aoai-005', 'dvue-aoai-001'],
    pdue: ['pdue-aoai-009', 'pdue-aoai-006'],
};

const regionalAlias = /^gpt-(?:5\.6|6(?:\.\d+)?)(?:-[a-z0-9]+)*$/;

async function discoverPin(r, region, model) {
    const cache = ngx.shared.model_pins;
    const key = `${region}:${model}`;
    const cached = cache.get(key);
    if (cached !== undefined) {
        return cached;
    }

    const prefixes = deploymentPrefixes[region];
    for (let i = 0; i < prefixes.length; i += 1) {
        const deployment = `${prefixes[i]}-${model}`;
        const reply = await r.subrequest('/_amd_model_lookup', {
            args: `deployment=${deployment}`,
            method: 'GET',
            body: '',
        });
        if (reply.status === 404) {
            continue;
        }
        if (reply.status !== 200) {
            throw new Error(`Model lookup for ${deployment} returned HTTP ${reply.status}`);
        }
        const metadata = JSON.parse(reply.responseText);
        if (!metadata || typeof metadata.id !== 'string' || metadata.id.toLowerCase() !== model) {
            throw new Error(`Model lookup for ${deployment} returned an unexpected model`);
        }

        // Use the first saved pin if another request resolved this alias concurrently.
        cache.add(key, deployment);
        return cache.get(key);
    }
}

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

    const region = r.variables.pin_group;
    const model = payload.model.toLowerCase();
    const instances = region === 'pdue' ? pdue : dvue;
    let deployment;
    if (Object.prototype.hasOwnProperty.call(instances, model)) {
        deployment = instances[model];
    } else if (regionalAlias.test(model)) {
        try {
            deployment = await discoverPin(r, region, model);
        } catch (error) {
            r.error(error.message);
            reject(r, 502, `Could not verify a ${region} deployment for ${model}.`);
            return;
        }
        if (deployment === undefined) {
            reject(r, 400, `No ${region} deployment found for ${model}.`);
            return;
        }
    }

    if (deployment !== undefined) {
        payload.model = deployment;
        r.variables.amd_request_body = JSON.stringify(payload);
    } else {
        r.rawVariables.amd_request_body = body;
    }
}

export default {rewrite};
