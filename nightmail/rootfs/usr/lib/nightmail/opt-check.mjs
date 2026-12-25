// Startup check of the options that Nightmail itself validates when the API and the runner start.
// A bad value there is not stopped by the Supervisor's schema and makes both processes crash-loop with a
// CONFIG_INVALID line that names no option, so init runs this first. It calls Nightmail's own loadConfig,
// so the rules are exactly upstream's (nothing is copied), around a throwaway valid environment.
//
// In (environment, never argv): NM_CHK_ISSUER, NM_CHK_REGION, NM_CHK_ACR, as the app would get them
// ("" for the issuer and the ACR means not set; "" for the region is refused, as upstream refuses it).
// Out: the upstream names of the rejected settings, one per line (ACCOUNT_ISSUER, DEFAULT_SES_REGION,
// ACCOUNT_REQUIRED_ACR), exit 1. Exit 0 when all three are accepted. Exit 2 when the check itself could not
// run (the caller must not block the app then). The values are never printed.

const realWrite = process.stdout.write.bind(process.stdout);
// loadConfig logs a JSON line for some invalid settings; nothing of that belongs in the init log.
process.stdout.write = () => true;
process.stderr.write = () => true;

const finish = (code, text = '') => {
    if (text) realWrite(text);
    process.exit(code);
};

const base = {
    NODE_ENV: 'production', PORT: '8787', HOST: '127.0.0.1',
    NIGHTMAIL_ROOT_SECRET: 'a'.repeat(64),
    DATABASE_URL: 'postgres://check:check@127.0.0.1:5432/check',
    PUBLIC_URL: 'https://check.example',
    S3_BUCKET: 'check', S3_REGION: 'us-east-1', S3_ENDPOINT: 'http://127.0.0.1:3900',
    S3_ACCESS_KEY_ID: `GK${'a'.repeat(24)}`, S3_SECRET_ACCESS_KEY: 'b'.repeat(64),
    ENABLE_LIVE_SES: 'false',
};
const ours = ['ACCOUNT_ISSUER', 'DEFAULT_SES_REGION', 'ACCOUNT_REQUIRED_ACR'];

try {
    const { loadConfig } = await import('/opt/nightmail/dist/config.js');
    try {
        loadConfig({ ...base });
    } catch {
        finish(2); // the throwaway environment itself is not accepted: this check is out of date
    }
    try {
        loadConfig({
            ...base,
            ACCOUNT_ISSUER: process.env.NM_CHK_ISSUER ?? '',
            DEFAULT_SES_REGION: process.env.NM_CHK_REGION ?? '',
            ACCOUNT_REQUIRED_ACR: process.env.NM_CHK_ACR ?? '',
        });
    } catch (error) {
        const named = /^Missing or invalid server configuration: (.*)\.$/.exec(String(error?.message))?.[1]?.split(', ') ?? [];
        const bad = ours.filter((name) => named.includes(name));
        if (bad.length) finish(1, `${bad.join('\n')}\n`);
        finish(2);
    }
    finish(0);
} catch {
    finish(2);
}
