// Test helper, copied into a container and run there so that no key material leaves it.
//   facts [key-file]      one line of booleans about the stored private JWK (no values)
//   d | x [key-file]      print one member (d: for a pattern file inside the container; x: public control)
//   roundtrip [key-file]  stdin = `docker logs`: take the PUBLIC JWK of every registration block, sign with the
//                         private key (WebCrypto ECDSA P-256 / SHA-256, imported exactly like the app does) and verify
//                         with the printed public key; also verify a tampered message is rejected
import { createHash, webcrypto } from 'node:crypto';
import { readFileSync } from 'node:fs';

const [command, keyFile = '/data/secrets/oidc_client_key.json'] = process.argv.slice(2);
const priv = JSON.parse(readFileSync(keyFile, 'utf8'));
const thumbprint = createHash('sha256')
    .update(JSON.stringify({ crv: priv.crv, kty: priv.kty, x: priv.x, y: priv.y }))
    .digest('base64url');
const alg = { name: 'ECDSA', namedCurve: 'P-256' };
const sig = { name: 'ECDSA', hash: 'SHA-256' };

if (command === 'facts') {
    console.log([
        priv.kty === 'EC', priv.crv === 'P-256', priv.alg === 'ES256', priv.use === 'sig',
        priv.kid === thumbprint, typeof priv.d === 'string' && priv.d.length > 0,
    ].join(' '));
} else if (command === 'd') {
    process.stdout.write(`${priv.d}\n`);
} else if (command === 'x') {
    process.stdout.write(`${priv.x}\n`);
} else if (command === 'roundtrip') {
    const lines = readFileSync(0, 'utf8').split('\n');
    const pubs = [];
    lines.forEach((line, i) => {
        if (line.includes('Public key (JWK), one line:')) pubs.push((lines[i + 1] ?? '').replace(/^.*?\[nightmail\] /, ''));
    });
    const distinct = new Set(pubs).size;
    let verify = false;
    let tampered = true;
    let hasD = true;
    try {
        const pub = JSON.parse(pubs[pubs.length - 1]);
        hasD = 'd' in pub;
        const signKey = await webcrypto.subtle.importKey('jwk', priv, alg, false, ['sign']);
        const verifyKey = await webcrypto.subtle.importKey('jwk', pub, alg, false, ['verify']);
        const message = new TextEncoder().encode(`round trip ${Date.now()}`);
        const signature = await webcrypto.subtle.sign(sig, signKey, message);
        verify = await webcrypto.subtle.verify(sig, verifyKey, signature, message);
        tampered = await webcrypto.subtle.verify(sig, verifyKey, signature, new TextEncoder().encode('another message'));
    } catch {
        verify = false;
    }
    console.log(`blocks=${pubs.length} distinct=${distinct} verify=${verify} tampered=${tampered} pub_has_d=${hasD}`);
} else {
    console.error('usage: oidc-check.mjs facts|d|x|roundtrip [key-file]');
    process.exit(2);
}
