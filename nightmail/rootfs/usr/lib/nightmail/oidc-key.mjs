// OIDC client key helper (node). Commands:
//   generate   print a new ES256 private JWK (one line) with an RFC 7638 kid
//   validate   read a private JWK on stdin; exit 0 if the app can use it
//   public     read a private JWK on stdin; print its PUBLIC half (one line)
// Keys travel on stdin/stdout only, never in argv. Error text never contains
// any part of the input (a JSON parse error would quote it), so callers may log it.
import { createHash, generateKeyPairSync, webcrypto } from 'node:crypto';
import { readFileSync } from 'node:fs';

const fail = (message) => {
    process.stderr.write(`${message}\n`);
    process.exit(1);
};

// RFC 7638: SHA-256 over the required members in lexicographic order, no whitespace.
const thumbprint = (jwk) =>
    createHash('sha256').update(JSON.stringify({ crv: jwk.crv, kty: jwk.kty, x: jwk.x, y: jwk.y })).digest('base64url');

const readKey = () => {
    let jwk;
    try {
        jwk = JSON.parse(readFileSync(0, 'utf8'));
    } catch {
        fail('it is not valid JSON');
    }
    if (typeof jwk !== 'object' || jwk === null || Array.isArray(jwk)) fail('it is not a JSON object');
    return jwk;
};

const check = async (jwk) => {
    if (jwk.kty !== 'EC') fail('"kty" must be "EC"');
    if (jwk.crv !== 'P-256') fail('"crv" must be "P-256"');
    for (const member of ['x', 'y', 'd']) {
        if (typeof jwk[member] !== 'string' || jwk[member] === '') fail(`"${member}" is missing`);
    }
    if (typeof jwk.kid !== 'string' || jwk.kid.trim() === '') fail('"kid" is missing or empty');
    // The same import the app does at the first sign-in (api/src/auth/account-login.ts): a malformed
    // or inconsistent key, or a conflicting "alg"/"use"/"key_ops", fails here instead of there.
    try {
        await webcrypto.subtle.importKey('jwk', jwk, { name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign']);
    } catch {
        fail('the app cannot import it as a P-256 signing key (check x, y, d and any alg/use/key_ops members)');
    }
};

const [command] = process.argv.slice(2);
try {
    if (command === 'generate') {
        const { privateKey } = generateKeyPairSync('ec', { namedCurve: 'P-256' });
        const { x, y, d } = privateKey.export({ format: 'jwk' });
        const base = { kty: 'EC', crv: 'P-256', x, y };
        process.stdout.write(`${JSON.stringify({ ...base, d, use: 'sig', alg: 'ES256', kid: thumbprint(base) })}\n`);
    } else if (command === 'validate') {
        await check(readKey());
    } else if (command === 'public') {
        const jwk = readKey();
        await check(jwk);
        process.stdout.write(`${JSON.stringify({ kty: 'EC', crv: 'P-256', x: jwk.x, y: jwk.y, kid: jwk.kid, alg: 'ES256', use: 'sig' })}\n`);
    } else {
        fail('usage: oidc-key.mjs generate|validate|public');
    }
} catch {
    fail('unexpected error while handling the key');
}
