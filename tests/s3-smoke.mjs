// Exercises Garage through the image's own AWS SDK exactly as upstream builds
// its client (adapters/storage.js). Run INSIDE the container as `nightmail`
// with the app environment (S3_*), e.g. via tests/smoke.sh.
//
//   node s3-smoke.mjs            full Put/Get/List/Delete cycle
//   node s3-smoke.mjs put-marker store a persistent object
//   node s3-smoke.mjs check-marker verify that object is still there
import { createRequire } from 'node:module';

const require = createRequire('/opt/nightmail/package.json');
const s3 = require('@aws-sdk/client-s3');
const { FetchHttpHandler } = require('@smithy/fetch-http-handler');

const env = process.env;
for (const name of ['S3_BUCKET', 'S3_ENDPOINT', 'S3_REGION', 'S3_ACCESS_KEY_ID', 'S3_SECRET_ACCESS_KEY']) {
  if (!env[name]) throw new Error(`${name} is not set`);
}
const client = new s3.S3Client({
  region: env.S3_REGION,
  endpoint: env.S3_ENDPOINT,
  forcePathStyle: true,
  credentials: { accessKeyId: env.S3_ACCESS_KEY_ID, secretAccessKey: env.S3_SECRET_ACCESS_KEY },
  requestHandler: new FetchHttpHandler({ requestTimeout: 15000 }),
  maxAttempts: 2,
});
const Bucket = env.S3_BUCKET;
const text = (res) => res.Body.transformToString();
let failed = 0;

async function check(label, fn) {
  try {
    const detail = await fn();
    console.log(`PASS ${label}${detail ? ` (${detail})` : ''}`);
  } catch (err) {
    failed += 1;
    console.log(`FAIL ${label}: ${err.name}: ${err.message}`);
  }
}

const mode = process.argv[2] ?? 'full';
console.log(
  `checksum env: AWS_REQUEST_CHECKSUM_CALCULATION=${env.AWS_REQUEST_CHECKSUM_CALCULATION ?? '(default)'} ` +
    `AWS_RESPONSE_CHECKSUM_VALIDATION=${env.AWS_RESPONSE_CHECKSUM_VALIDATION ?? '(default)'}`,
);

if (mode === 'put-marker') {
  await check('put marker object', async () => {
    await client.send(new s3.PutObjectCommand({ Bucket, Key: 'phase2/marker.txt', Body: 'survives-restart' }));
  });
} else if (mode === 'check-marker') {
  await check('marker object survived', async () => {
    const body = await text(await client.send(new s3.GetObjectCommand({ Bucket, Key: 'phase2/marker.txt' })));
    if (body !== 'survives-restart') throw new Error('content differs');
  });
} else {
  const key = `phase2/smoke-${Date.now()}.txt`;
  const body = 'hello from the nightmail-hassio smoke test';
  await check('PutObject', async () => {
    await client.send(new s3.PutObjectCommand({ Bucket, Key: key, Body: body, ContentType: 'text/plain' }));
  });
  await check('PutObject IfNoneMatch=* (new key)', async () => {
    await client.send(new s3.PutObjectCommand({ Bucket, Key: `${key}.once`, Body: body, IfNoneMatch: '*' }));
  });
  // Informational: Garage 2.3.0 accepts the header but does not enforce it (the
  // second write overwrites). Upstream only uses createIfAbsent for the optional
  // analytics daily salt, so this is reported, not failed.
  await check('PutObject IfNoneMatch=* on an existing key (informational)', async () => {
    try {
      await client.send(new s3.PutObjectCommand({ Bucket, Key: `${key}.once`, Body: `${body} v2`, IfNoneMatch: '*' }));
    } catch (err) {
      return `refused with ${err.$metadata?.httpStatusCode}: conditional writes are enforced`;
    }
    return 'accepted and overwritten: If-None-Match is NOT enforced by this Garage';
  });
  await check('GetObject', async () => {
    const got = await text(await client.send(new s3.GetObjectCommand({ Bucket, Key: key })));
    if (got !== body) throw new Error('content differs');
  });
  await check('ListObjectsV2', async () => {
    const res = await client.send(new s3.ListObjectsV2Command({ Bucket, Prefix: 'phase2/' }));
    if (!(res.Contents ?? []).some((o) => o.Key === key)) throw new Error('key missing from listing');
    return `${res.KeyCount} keys`;
  });
  await check('DeleteObject', async () => {
    await client.send(new s3.DeleteObjectCommand({ Bucket, Key: key }));
    await client.send(new s3.DeleteObjectCommand({ Bucket, Key: `${key}.once` }));
    const res = await client.send(new s3.ListObjectsV2Command({ Bucket, Prefix: key }));
    if ((res.Contents ?? []).length) throw new Error('object still listed');
  });
}
process.exit(failed ? 1 : 0);
