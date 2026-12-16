'use strict';

const crypto = require('node:crypto');
const https = require('node:https');

let sts;
let AssumeRoleCommand;
let s3;
let GetObjectCommand;
let cachedJwks;
let cachedJwksExpiresAt = 0;
let cachedBrokerConfig;
let cachedBrokerConfigExpiresAt = 0;

const enterpriseURL = normalizeOptionalURL(process.env.GITHUB_ENTERPRISE_URL || '');
const configuredIssuer = String(process.env.GITHUB_TOKEN_ISSUER || '').trim();
const issuer = normalizeOptionalURL(configuredIssuer || defaultIssuerForEnterpriseURL(enterpriseURL));

// Mirrors the platform-aware issuer derivation in the Terraform locals and
// pkg/githubplatform: GHE.com tenants issue from token.actions.SUB.ghe.com,
// GHES from {enterprise}/_services/token, github.com from the fixed issuer.
function defaultIssuerForEnterpriseURL(url) {
  if (!url) return 'https://token.actions.githubusercontent.com';
  const match = url.toLowerCase().match(/^https:\/\/(?:api\.)?([^./]+)\.ghe\.com$/);
  if (match) return `https://token.actions.${match[1]}.ghe.com`;
  return `${url}/_services/token`;
}

// ghesHostForEnterpriseURL returns the host of a GitHub Enterprise Server, and
// nothing for github.com and GHE.com. The stack's platform alone turns the
// GHES rules on: a token never selects them by what it lacks.
function ghesHostForEnterpriseURL(url) {
  if (!url || /^https:\/\/(?:api\.)?[^./]+\.ghe\.com$/.test(url.toLowerCase())) return '';
  return new URL(url).host;
}
const bucketArn = process.env.CACHE_BUCKET_ARN;
const bucketName = bucketNameFromArn(bucketArn);
// This broker isolates only Magic Cache data under scoped-cache/*. Direct S3
// clients use the runner instance profile and the stack-shared cache/*
// namespace; repository prefixes there prevent collisions but are not an IAM
// isolation boundary. Keep cache/* out of every broker session policy.
// The control planes (fleet and flex) publish GitHub's OIDC JWKS to this key
// every 5 minutes (pkg/jwkscache); the broker validates runtime tokens
// exclusively against that S3 copy and never fetches from GitHub itself. The
// copy is accepted regardless of age — a stale key set still verifies
// signatures correctly, and rotation lag is bounded by the refresh interval.
const jwksObjectKey = 'agents/github-jwks.json';
// GitHub Enterprise Server signs runtime tokens that name no repository or
// run, so there the control plane states which repository and ref an instance
// runs a job of, in an object it creates once and the instance can neither
// write nor delete (pkg/cachebinding). Its key ends in the caller's verified
// STS user ID.
const ghesHost = ghesHostForEnterpriseURL(enterpriseURL);
const cacheBindingPrefix = 'runners/cache-bindings/';
const jwksCacheTTLMS = 2 * 60 * 1000;
const brokerConfigObjectKey = 'agents/broker-config.json';
const brokerConfigCacheTTLMS = 5 * 60 * 1000;
const runnerRoleArn = process.env.RUNNER_ROLE_ARN;
const expectedAWSPartition = partitionFromArn(runnerRoleArn);
const expectedAccountID = accountIDFromArn(runnerRoleArn);
// RunsOn v4 hosts (docs/v4/BYOC.md): a guest of an enrolled host has no
// instance role. Its sandboxd holds a session of this role, named after the
// guest (host-<host id>.<hex>), and redeems runtime tokens as an instance's
// does. Empty on stacks without hosts: such callers are then refused.
const guestRoleArn = String(process.env.GUEST_ROLE_ARN || '').trim();
// RunsOn v4: the roles its controller makes for runners with policies of
// their own (runners.<name>.policies) are named <stack>.<region>.ci.<runner>
// on EC2 and <stack>.<region>.cihg.<runner> on enrolled hosts (trusted by the
// controller only). A stack name and a region hold no dot, so no other
// stack's role starts so, nor the stack's in another region. Their sessions
// get brokered sessions of the runner role too.
const runnerRoleNamePrefix = String(process.env.RUNNER_ROLE_NAME_PREFIX || '').trim();
const guestRoleNamePrefix = runnerRoleNamePrefix.endsWith('.ci.')
  ? `${runnerRoleNamePrefix.slice(0, -3)}cihg.`
  : '';
const expectedAWSRegion = process.env.AWS_REGION || process.env.AWS_DEFAULT_REGION || '';
const sessionDurationSeconds = Number(process.env.SESSION_DURATION_SECONDS || '3600');
const brokeredTagKey = 'runs-on-cache-brokered';
const brokeredTagValue = 'true';
const brokeredSessionNamePrefix = 'runs-on-cache-';
const repositoryTagKey = 'runs-on-cache-repository';
const maxAssumeRolePolicyChars = 2048;

async function handler(event) {
  const input = normalizeEvent(event);
  // The caller-identity proof is the anti-abuse gate: only an assumed session
  // of this account's runner role can redeem a runtime token for credentials.
  const caller = await fetchCallerIdentity(input.caller_identity);

  // Scoped credentials are only ever minted from a job's runtime token: the
  // agent's Magic Cache server is the sole consumer, and every cache-protocol
  // request carries one. There is no token-less base path.
  if (input.runtime_token === '') {
    throw new Error('runtime token is required');
  }
  const token = await validateRuntimeToken(input.runtime_token);
  const ac = normalizeAccessControls(token.payload.ac);
  // The cache prefix is a pure function of the GitHub-signed token: the same
  // signature that authorizes the ac scopes carries the repository ID, so a
  // token can only ever mint credentials into its own repository's prefix.
  // A GHES token carries no repository, so the instance's binding names it.
  const ids = await jobRepositoryIDs(token.payload, caller.userID);
  if (ids === null) {
    // Fleet runners wait for their binding on most jobs. That wait is an
    // answer, not a failure: a thrown error would count in the function's
    // Errors metric at every poll.
    return { binding_pending: true };
  }
  const { ownerID, repoID } = ids;
  await validateAllowedOwner(ownerID);
  const repository = repositoryPath(ownerID, repoID);
  const scopedAC = constrainAccessControls(ac, ids);

  if (input.mode === 'git') {
    return mintGitCredentials({ caller, ownerID, repoID, repository, ac: scopedAC, tokenExp: token.payload.exp });
  }

  const readPrefixes = prefixesFor(ownerID, repoID, scopedAC.readScopes);
  const writePrefixes = prefixesFor(ownerID, repoID, scopedAC.writeScopes);
  if (readPrefixes.length === 0 && writePrefixes.length === 0) {
    throw new Error('runtime token has no usable cache scopes');
  }
  const durationSeconds = sessionDuration(token.payload.exp);

  const assumed = await getSTSClient().send(new AssumeRoleCommand(buildAssumeRoleInput({
    instanceID: caller.instanceID,
    ownerID,
    repoID,
    durationSeconds,
    readPrefixes,
    writePrefixes,
  })));

  return {
    access_key_id: assumed.Credentials.AccessKeyId,
    secret_access_key: assumed.Credentials.SecretAccessKey,
    session_token: assumed.Credentials.SessionToken,
    expiration: assumed.Credentials.Expiration.toISOString(),
    repository,
    read_prefixes: readPrefixes,
    write_prefixes: writePrefixes,
    expires_at: assumed.Credentials.Expiration.toISOString(),
  };
}

// The git cache follows Magic Cache's scopes: a job stores fetch responses and
// coordination claims only under its own ref's prefix, and reads that prefix
// first, then those of the other refs its token may read (usually the default
// branch). A pull request therefore cannot store anything its base branch's
// jobs read.
async function mintGitCredentials({ caller, ownerID, repoID, repository, ac, tokenExp }) {
  const prefixes = gitPrefixesFor(ownerID, repoID, ac);
  if (prefixes.read.length === 0) {
    throw new Error('runtime token has no usable cache scopes');
  }
  const assumed = await getSTSClient().send(new AssumeRoleCommand(buildAssumeRoleInput({
    instanceID: caller.instanceID,
    ownerID,
    repoID,
    durationSeconds: sessionDuration(tokenExp),
    policy: buildGitSessionPolicy(prefixes),
  })));
  return {
    access_key_id: assumed.Credentials.AccessKeyId,
    secret_access_key: assumed.Credentials.SecretAccessKey,
    session_token: assumed.Credentials.SessionToken,
    expiration: assumed.Credentials.Expiration.toISOString(),
    repository,
    git_write_prefix: prefixes.write,
    git_read_prefixes: prefixes.read,
    expires_at: assumed.Credentials.Expiration.toISOString(),
  };
}

// gitPrefixesFor returns where a token's job may store git cache entries (its
// one write scope; none when the token has no or several write scopes) and
// where it may read them, the write prefix first. The literal git segment
// keeps them apart from Magic Cache's scope segments.
function gitPrefixesFor(ownerID, repoID, ac) {
  const root = `scoped-cache/${repositoryPath(ownerID, repoID)}/git`;
  const write = ac.writeScopes.length === 1 ? `${root}/${scopeSegment(ac.writeScopes[0])}` : '';
  const read = ac.readScopes.map((scope) => `${root}/${scopeSegment(scope)}`).filter((prefix) => prefix !== write);
  return { write, read: write ? [write, ...read] : read };
}

// No s3:ListBucket: the git cache never lists, and reads the AccessDenied S3
// then returns for a missing object as a miss.
function buildGitSessionPolicy({ write, read }) {
  const statements = [
    {
      Effect: 'Allow',
      Action: 's3:GetObject',
      Resource: read.map((prefix) => `${bucketArn}/${prefix}/*`),
    },
  ];
  if (write) {
    statements.push({
      Effect: 'Allow',
      Action: ['s3:PutObject', 's3:DeleteObject', 's3:AbortMultipartUpload'],
      Resource: `${bucketArn}/${write}/*`,
    });
  }
  return { Version: '2012-10-17', Statement: statements };
}

function getSTSClient() {
  if (!sts) {
    const awsSTS = require('@aws-sdk/client-sts');
    AssumeRoleCommand = awsSTS.AssumeRoleCommand;
    sts = new awsSTS.STSClient({});
  }
  return sts;
}

function getS3Client() {
  if (!s3) {
    const awsS3 = require('@aws-sdk/client-s3');
    GetObjectCommand = awsS3.GetObjectCommand;
    s3 = new awsS3.S3Client({});
  }
  return s3;
}

// In Lambda, load the SDK and resolve the function's credentials during the
// init phase, so a new container's first call does not do it while a job's
// first Magic Cache request waits. Tests load this module without the SDK.
if (process.env.AWS_LAMBDA_FUNCTION_NAME) {
  for (const client of [getSTSClient(), getS3Client()]) {
    client.config.credentials().catch(() => {});
  }
}

// setS3ClientForTesting injects a fake S3 client and command constructor so
// unit tests can serve JWKS payloads without the AWS SDK. Also resets the
// in-memory JWKS cache so each test starts cold.
function setS3ClientForTesting(client, commandCtor) {
  s3 = client;
  GetObjectCommand = commandCtor;
  cachedJwks = undefined;
  cachedJwksExpiresAt = 0;
  cachedBrokerConfig = undefined;
  cachedBrokerConfigExpiresAt = 0;
}

function normalizeEvent(event) {
  const body = typeof event === 'string' ? JSON.parse(event) : event;
  if (!body || typeof body !== 'object') {
    throw new Error('missing request body');
  }
  const runtimeToken = typeof body.runtime_token === 'string' ? body.runtime_token.trim() : '';
  const mode = body.mode === undefined || body.mode === '' ? 'cache' : body.mode;
  if (mode !== 'cache' && mode !== 'git') {
    throw new Error('unknown broker mode');
  }
  return {
    runtime_token: runtimeToken,
    mode,
    caller_identity: normalizeCallerIdentityProof(body.caller_identity),
  };
}

async function validateRuntimeToken(token) {
  // This is the Actions runtime/cache token, not the OIDC identity token. It is
  // still verified against GitHub's token issuer/JWKS before trusting its ac claim.
  const parts = token.split('.');
  if (parts.length !== 3) {
    throw new Error('runtime token is not a JWT');
  }
  const header = JSON.parse(base64urlDecode(parts[0]).toString('utf8'));
  const payload = JSON.parse(base64urlDecode(parts[1]).toString('utf8'));
  // GHES names the signing key by its certificate thumbprint (x5t) and issues
  // runtime tokens under its bare host, not under the OIDC issuer URL.
  const keyID = header.kid || (ghesHost !== '' && header.x5t);
  if (header.alg !== 'RS256' || typeof keyID !== 'string' || keyID === '') {
    throw new Error('runtime token uses an unsupported signing algorithm');
  }
  if (payload.iss !== issuer && (ghesHost === '' || payload.iss !== ghesHost)) {
    throw new Error('runtime token issuer is not trusted');
  }
  const now = Math.floor(Date.now() / 1000);
  if (typeof payload.nbf === 'number' && payload.nbf > now + 60) {
    throw new Error('runtime token is not active yet');
  }
  if (typeof payload.exp !== 'number' || payload.exp <= now) {
    throw new Error('runtime token is expired');
  }

  const signedBy = header.kid
    ? (key) => key.kid === header.kid
    : (key) => key.x5t === keyID || key.kid === thumbprintHex(keyID);
  let jwk = (await loadJwks()).keys.find(signedBy);
  if (!jwk) {
    // A kid miss on a warm Lambda usually means GitHub rotated the signing
    // key inside our in-memory cache window; re-read the S3 copy once before
    // rejecting. If the control plane has not refreshed the copy yet the
    // mint fails until its next 5-minute pass — agents retry.
    cachedJwksExpiresAt = 0;
    jwk = (await loadJwks()).keys.find(signedBy);
  }
  if (!jwk) {
    throw new Error('runtime token signing key is not trusted');
  }
  if (jwk.kty !== 'RSA') {
    throw new Error('runtime token signing key type is not supported');
  }
  const verifier = crypto.createVerify('RSA-SHA256');
  verifier.update(`${parts[0]}.${parts[1]}`);
  verifier.end();
  const ok = verifier.verify(crypto.createPublicKey({ key: jwk, format: 'jwk' }), base64urlDecode(parts[2]));
  if (!ok) {
    throw new Error('runtime token signature is invalid');
  }
  return { header, payload };
}

// thumbprintHex is an x5t thumbprint the way GHES writes it as a JWKS kid.
function thumbprintHex(x5t) {
  return base64urlDecode(x5t).toString('hex').toUpperCase();
}

async function loadJwks() {
  const now = Date.now();
  if (cachedJwks && cachedJwksExpiresAt > now) {
    return cachedJwks;
  }
  cachedJwks = await loadJwksFromS3();
  cachedJwksExpiresAt = now + jwksCacheTTLMS;
  return cachedJwks;
}

async function loadJwksFromS3() {
  let output;
  try {
    output = await getS3Client().send(new GetObjectCommand({
      Bucket: bucketName,
      Key: jwksObjectKey,
    }));
  } catch (err) {
    // Without ListBucket a missing object surfaces as 403 AccessDenied, so a
    // miss and a permission problem are indistinguishable here — both mean
    // the broker cannot mint until the control plane publishes the JWKS.
    throw new Error(`JWKS cache object s3://${bucketName}/${jwksObjectKey} is unavailable (the control plane publishes it every 5 minutes — is the app running?): ${err.message}`);
  }
  const payload = JSON.parse(await bodyToString(output.Body));
  if (payload.issuer !== issuer) {
    throw new Error(`JWKS cache issuer ${payload.issuer} does not match configured issuer ${issuer}`);
  }
  if (!Array.isArray(payload.keys) || payload.keys.length === 0) {
    throw new Error('JWKS cache object contains no keys');
  }
  return { keys: payload.keys };
}

async function loadBrokerConfig() {
  const now = Date.now();
  if (cachedBrokerConfig !== undefined && cachedBrokerConfigExpiresAt > now) {
    return cachedBrokerConfig;
  }
  let output;
  try {
    output = await getS3Client().send(new GetObjectCommand({
      Bucket: bucketName,
      Key: brokerConfigObjectKey,
    }));
  } catch (err) {
    const code = err && (err.name || err.Code);
    const status = err && err.$metadata && err.$metadata.httpStatusCode;
    if (code === 'NoSuchKey' || code === 'NotFound' || code === 'AccessDenied' || status === 404 || status === 403) {
      cachedBrokerConfig = null;
      cachedBrokerConfigExpiresAt = now + brokerConfigCacheTTLMS;
      return null;
    }
    throw new Error(`broker config object s3://${bucketName}/${brokerConfigObjectKey} could not be read: ${err.message}`);
  }
  const payload = JSON.parse(await bodyToString(output.Body));
  if (!payload || typeof payload !== 'object' || Array.isArray(payload)) {
    throw new Error('broker config object must be a JSON object');
  }
  let allowedOwnerIDs = null;
  if (payload.allowed_owner_ids !== undefined && payload.allowed_owner_ids !== null) {
    if (!Array.isArray(payload.allowed_owner_ids)) {
      throw new Error('broker config allowed_owner_ids must be an array');
    }
    if (payload.allowed_owner_ids.length > 0) {
      allowedOwnerIDs = new Set(payload.allowed_owner_ids.map((id) => requiredNumericClaim(id, 'allowed_owner_ids')));
    }
  }
  cachedBrokerConfig = { allowedOwnerIDs };
  cachedBrokerConfigExpiresAt = now + brokerConfigCacheTTLMS;
  return cachedBrokerConfig;
}

async function validateAllowedOwner(ownerID) {
  // GHES runtime tokens carry no repository_owner_id claim (ownerID is 0,
  // unassertedOwnerID), so a broker-config.json allowlist must never reject
  // GHES jobs. GHE.com tokens also omit repository_owner_id.
  if (ghesHost !== '' || (enterpriseURL !== '' && ownerID === unassertedOwnerID)) {
    return;
  }
  const config = await loadBrokerConfig();
  if (!config || !config.allowedOwnerIDs || config.allowedOwnerIDs.size === 0) {
    return;
  }
  if (!config.allowedOwnerIDs.has(ownerID)) {
    throw new Error('runtime token repository_owner_id is not allowed');
  }
}

async function bodyToString(body) {
  if (!body) {
    return '';
  }
  if (typeof body.transformToString === 'function') {
    return body.transformToString();
  }
  const chunks = [];
  for await (const chunk of body) {
    chunks.push(Buffer.from(chunk));
  }
  return Buffer.concat(chunks).toString('utf8');
}

// httpsGetText reads a small HTTPS response with node:https. fetch loads its
// HTTP client on first use, which took about 0.7 s of a new container's first
// call at 128 MB. The deadline covers the whole exchange, so a stalled
// connection fails the call instead of holding it until the Lambda timeout.
function httpsGetText(url, failure) {
  return new Promise((resolve, reject) => {
    https.get(url, { signal: AbortSignal.timeout(10_000) }, (res) => {
      let body = '';
      res.setEncoding('utf8');
      res.on('error', reject);
      res.on('data', (chunk) => {
        body += chunk;
      });
      res.on('end', () => {
        if (res.statusCode < 200 || res.statusCode > 299) {
          reject(new Error(`${failure}: ${res.statusCode}`));
          return;
        }
        resolve(body);
      });
    }).on('error', reject);
  });
}

async function fetchCallerIdentity(proof) {
  // Replay is bounded by X-Amz-Expires, then STS verifies that the signed URL was
  // minted by the caller's current instance role credentials.
  const url = validateCallerIdentityProof(proof).url;
  const xml = await httpsGetText(url, 'failed to verify caller identity');
  const accountID = extractXMLTag(xml, 'Account');
  if (accountID !== expectedAccountID) {
    throw new Error('caller identity account does not match runner role account');
  }
  const userID = extractXMLTag(xml, 'UserId');
  const instanceID = instanceIDFromCallerUserID(userID);
  const arn = extractXMLTag(xml, 'Arn');
  validateCallerArn(arn, instanceID);
  return { userID, instanceID, arn };
}

function normalizeCallerIdentityProof(raw) {
  if (!raw || typeof raw !== 'object') {
    throw new Error('missing caller identity proof');
  }
  const url = typeof raw.url === 'string' ? raw.url.trim() : '';
  if (url === '') {
    throw new Error('missing caller identity proof URL');
  }
  return { url };
}

function validateCallerIdentityProof(proof) {
  const normalized = normalizeCallerIdentityProof(proof);
  let parsed;
  try {
    parsed = new URL(normalized.url);
  } catch (err) {
    throw new Error(`caller identity proof URL is invalid: ${err.message}`);
  }
  if (parsed.protocol !== 'https:') {
    throw new Error('caller identity proof must use https');
  }
  if (parsed.searchParams.get('Action') !== 'GetCallerIdentity' || parsed.searchParams.get('Version') !== '2011-06-15') {
    throw new Error('caller identity proof must call STS GetCallerIdentity');
  }
  if (parsed.searchParams.get('X-Amz-Algorithm') !== 'AWS4-HMAC-SHA256') {
    throw new Error('caller identity proof must use SigV4 query signing');
  }
  if (parsed.searchParams.get('X-Amz-SignedHeaders') !== 'host') {
    throw new Error('caller identity proof signed headers are unsupported');
  }
  const expires = Number(parsed.searchParams.get('X-Amz-Expires'));
  if (!Number.isInteger(expires) || expires <= 0 || expires > 60) {
    throw new Error('caller identity proof expiry is invalid');
  }
  const credential = parsed.searchParams.get('X-Amz-Credential') || '';
  const credentialParts = credential.split('/');
  if (credentialParts.length !== 5 || credentialParts[3] !== 'sts' || credentialParts[4] !== 'aws4_request') {
    throw new Error('caller identity proof credential scope is invalid');
  }
  const signedRegion = credentialParts[2];
  if (expectedAWSRegion !== '' && signedRegion !== expectedAWSRegion) {
    throw new Error('caller identity proof region does not match Lambda region');
  }
  const host = parsed.hostname.toLowerCase();
  if (!stsHostnamesForRegion(expectedAWSPartition, signedRegion).includes(host)) {
    throw new Error('caller identity proof host is not an AWS STS endpoint');
  }
  if (!parsed.searchParams.has('X-Amz-Signature') || !parsed.searchParams.has('X-Amz-Security-Token')) {
    throw new Error('caller identity proof is not signed with temporary credentials');
  }
  return { url: parsed.toString(), region: signedRegion };
}

function validateCallerArn(arn, instanceID) {
  const expectedPrefix = `arn:${expectedAWSPartition}:sts::${expectedAccountID}:assumed-role/`;
  if (!arn.startsWith(expectedPrefix) || !arn.endsWith(`/${instanceID}`)) {
    throw new Error('caller identity is not an assumed runner role session');
  }
  const callerRole = arn.slice(expectedPrefix.length, arn.length - instanceID.length - 1);
  if (isGuestID(instanceID)) {
    // A guest's session is of the guest role (or a BYOC runner's own cihg role,
    // trusted only by the controller), and of no other: an instance role
    // session cannot name itself, but any other role's might be named like a
    // guest.
    const guestRoleName = roleNameFromArn(guestRoleArn);
    const ownGuestRole = guestRoleNamePrefix !== '' && callerRole.length > guestRoleNamePrefix.length && callerRole.startsWith(guestRoleNamePrefix);
    if (guestRoleName === '' || (callerRole !== guestRoleName && !ownGuestRole)) {
      throw new Error('caller identity role does not match guest role');
    }
    return;
  }
  const roleName = roleNameFromArn(runnerRoleArn);
  const ownRole = runnerRoleNamePrefix !== '' && callerRole.length > runnerRoleNamePrefix.length && callerRole.startsWith(runnerRoleNamePrefix);
  if (roleName !== '' && callerRole !== roleName && !ownRole) {
    throw new Error('caller identity role does not match runner role');
  }
}

const instanceIDPattern = /^i-[A-Fa-f0-9]{8,32}$/;
// hosts.GuestID: the host's id (16 hex), then the guest's own.
const guestIDPattern = /^host-[a-f0-9]{16}\.[a-f0-9]{16}$/;

function isGuestID(id) {
  return guestIDPattern.test(id);
}

function instanceIDFromCallerUserID(userID) {
  if (typeof userID !== 'string' || !/^[A-Za-z0-9+=,.@_-]+:[A-Za-z0-9.-]+$/.test(userID)) {
    throw new Error('caller identity user id is invalid');
  }
  const id = userID.slice(userID.lastIndexOf(':') + 1);
  if (!instanceIDPattern.test(id) && !(guestRoleArn !== '' && isGuestID(id))) {
    throw new Error('caller identity user id is invalid');
  }
  return normalizeRoleSessionName(id);
}

// unassertedOwnerID is the owner segment for tokens without a
// repository_owner_id claim. GitHub IDs are positive, so it never collides
// with a real owner's prefix.
const unassertedOwnerID = 0;

// tokenRepositoryIDs extracts the GitHub numeric repository and owner
// identifiers from a validated runtime token payload. GitHub mints them as
// decimal-string claims (test/fixtures/runtime-token-claims). repository_id
// is required and is the isolation key: repository IDs are unique and never
// reused within an issuer, and this broker trusts exactly one issuer. The
// owner only namespaces the prefix. GHE.com (data residency) tokens omit
// repository_owner_id (their owner_id is the repository's node ID), so those
// tokens use unassertedOwnerID; a present but malformed claim still fails
// closed.
function tokenRepositoryIDs(payload) {
  const repoID = requiredNumericClaim(payload.repository_id, 'repository_id');
  if (claimMissing(payload.repository_owner_id)) {
    return { ownerID: unassertedOwnerID, repoID };
  }
  return {
    ownerID: requiredNumericClaim(payload.repository_owner_id, 'repository_owner_id'),
    repoID,
  };
}

// jobRepositoryIDs names the repository a validated token's job belongs to:
// the token's own claims, or on GHES, whose tokens carry none, the repository
// and write scope ref the control plane bound the calling instance to, or null
// while it has bound none. Off GHES a token without the claim still fails
// closed in tokenRepositoryIDs.
async function jobRepositoryIDs(payload, callerUserID) {
  if (ghesHost === '' || !claimMissing(payload.repository_id)) {
    return tokenRepositoryIDs(payload);
  }
  // Without s3:ListBucket a missing object reads as AccessDenied: that is
  // "not bound yet". Fleet binds a runner when its job starts, and the agent
  // polls while the handler answers binding_pending. Any other failure (S3
  // unavailable, a binding that does not parse) is an error.
  let output;
  try {
    output = await getS3Client().send(new GetObjectCommand({
      Bucket: bucketName,
      Key: `${cacheBindingPrefix}${callerUserID}.json`,
    }));
  } catch (error) {
    const status = error?.$metadata?.httpStatusCode;
    if (error?.name === 'AccessDenied' || error?.name === 'NoSuchKey' || status === 403 || status === 404) {
      return null;
    }
    throw error;
  }
  const binding = JSON.parse(await bodyToString(output.Body));
  if (!Number.isSafeInteger(binding.repositoryId) || binding.repositoryId <= 0) {
    throw new Error('runner cache binding names no repository');
  }
  let writeScope = '';
  if (!claimMissing(binding.ref)) {
    if (typeof binding.ref !== 'string') {
      throw new Error('runner cache binding ref is invalid');
    }
    const trimmed = binding.ref.trim();
    if (trimmed !== '') {
      writeScope = normalizeScope(trimmed);
    }
  }
  return { ownerID: unassertedOwnerID, repoID: binding.repositoryId, writeScope };
}

// constrainAccessControls bounds a GHES job's write scopes to the ref recorded
// in its instance binding. A GHES runtime token names no repository or run, so
// without this a token from another repository's default branch could write
// into the bound repository's default-branch caches. Reads keep the token's
// scopes; a binding with no ref grants no write scopes.
function constrainAccessControls(ac, ids) {
  if (ids.writeScope === undefined) {
    return ac;
  }
  const writeScopes = ids.writeScope === ''
    ? []
    : ac.writeScopes.filter((scope) => scope === ids.writeScope);
  return {
    readScopes: ac.readScopes,
    writeScopes,
  };
}

function claimMissing(raw) {
  return raw === undefined || raw === null || raw === '';
}

function requiredNumericClaim(raw, name) {
  if (claimMissing(raw)) {
    throw new Error(`runtime token has no ${name} claim`);
  }
  const value = Number(raw);
  if (!Number.isSafeInteger(value) || value <= 0) {
    throw new Error(`runtime token ${name} claim is invalid`);
  }
  return value;
}

// repositoryPath is the {ownerId}/{repoId} pair used in scoped prefixes and
// the STS session tag. IDs are immutable, so the layout is rename-proof.
function repositoryPath(ownerID, repoID) {
  if (!Number.isSafeInteger(ownerID) || ownerID < unassertedOwnerID) {
    throw new Error('repository owner id is invalid');
  }
  if (!Number.isSafeInteger(repoID) || repoID <= 0) {
    throw new Error('repository id is invalid');
  }
  return `${ownerID}/${repoID}`;
}

function extractXMLTag(xml, tag) {
  const match = String(xml).match(new RegExp(`<${tag}>([^<]+)</${tag}>`));
  if (!match) {
    throw new Error(`caller identity response is missing ${tag}`);
  }
  return match[1];
}

function normalizeAccessControls(rawAC) {
  if (typeof rawAC !== 'string' || rawAC.trim() === '') {
    throw new Error('runtime token has no ac claim');
  }
  const entries = JSON.parse(rawAC);
  if (!Array.isArray(entries)) {
    throw new Error('runtime token ac claim must be an array');
  }
  const readScopes = new Set();
  const writeScopes = new Set();
  for (const entry of entries) {
    const scope = normalizeScope(entry && (entry.scope ?? entry.Scope));
    const permission = Number(entry && (entry.permission ?? entry.Permission));
    if (!scope || !Number.isInteger(permission)) {
      throw new Error('runtime token ac entry is invalid');
    }
    if ((permission & 1) !== 0) {
      readScopes.add(scope);
    }
    if ((permission & 2) !== 0) {
      writeScopes.add(scope);
    }
  }
  return {
    readScopes: [...readScopes].sort(),
    writeScopes: [...writeScopes].sort(),
  };
}

function normalizeScope(raw) {
  if (typeof raw !== 'string') {
    return '';
  }
  const scope = raw.trim();
  if (scope === '' || scope.includes('..') || scope.startsWith('/') || scope.includes('\\')) {
    throw new Error('runtime token ac scope is unsafe');
  }
  // Scopes only ever reach S3 paths and session policies as sha256 segments
  // (scopeSegment), so any git-valid ref text is acceptable here — branch
  // names like feature#123 or release=2026 must not be rejected. Control
  // characters are still refused for log hygiene.
  if (/[\u0000-\u001f\u007f]/.test(scope)) {
    throw new Error('runtime token ac scope contains unsupported characters');
  }
  return scope;
}

// scopeSegment returns the fixed-width path segment used for a cache scope in
// scoped bucket keys. Scopes are branch refs of arbitrary length; one prefix
// per scope is embedded in the STS session policy, so the segment must stay
// bounded or long branch names exceed the packed-policy quota
// (PackedPolicyTooLargeException). Must match the agent proxy's scopeSegment.
function scopeSegment(scope) {
  return crypto.createHash('sha256').update(scope, 'utf8').digest('hex').slice(0, 16);
}

function prefixesFor(ownerID, repoID, scopes) {
  if (scopes.length === 0) {
    return [];
  }
  const repository = repositoryPath(ownerID, repoID);
  return scopes.map((scope) => `scoped-cache/${repository}/${scopeSegment(scope)}/*`);
}

function buildSessionPolicy(ownerID, repoID, readPrefixes, writePrefixes) {
  if (readPrefixes.length === 0 && writePrefixes.length === 0) {
    throw new Error('runtime token has no usable cache scopes');
  }
  const statements = [
    {
      Effect: 'Allow',
      Action: 's3:ListBucket',
      Resource: bucketArn,
      Condition: {
        StringLike: {
          // Object access stays scoped per token below; list access is repo-wide
          // to keep the inline STS policy under the plaintext character limit.
          's3:prefix': `scoped-cache/${repositoryPath(ownerID, repoID)}/*`,
        },
      },
    },
  ];
  const writePrefixSet = new Set(writePrefixes);
  const readPrefixSet = new Set(readPrefixes);
  const readOnlyPrefixes = readPrefixes.filter((prefix) => !writePrefixSet.has(prefix));
  const readWritePrefixes = readPrefixes.filter((prefix) => writePrefixSet.has(prefix));
  const writeOnlyPrefixes = writePrefixes.filter((prefix) => !readPrefixSet.has(prefix));
  if (readOnlyPrefixes.length > 0) {
    statements.push({
      Effect: 'Allow',
      Action: 's3:GetObject',
      Resource: readOnlyPrefixes.map((prefix) => `${bucketArn}/${prefix}`),
    });
  }
  if (readWritePrefixes.length > 0) {
    statements.push({
      Effect: 'Allow',
      Action: ['s3:GetObject', 's3:PutObject', 's3:AbortMultipartUpload'],
      Resource: readWritePrefixes.map((prefix) => `${bucketArn}/${prefix}`),
    });
  }
  if (writeOnlyPrefixes.length > 0) {
    statements.push({
      Effect: 'Allow',
      Action: ['s3:PutObject', 's3:AbortMultipartUpload'],
      Resource: writeOnlyPrefixes.map((prefix) => `${bucketArn}/${prefix}`),
    });
  }
  return {
    Version: '2012-10-17',
    Statement: statements,
  };
}

function buildAssumeRoleInput({ instanceID, ownerID, repoID, durationSeconds, readPrefixes = [], writePrefixes = [], policy }) {
  const input = {
    RoleArn: runnerRoleArn,
    // The runner role's scoped-cache grants also check aws:userid, whose
    // assumed-role suffix is this RoleSessionName. Role tags can satisfy
    // aws:PrincipalTag, but raw EC2 instance-profile sessions cannot forge
    // this broker-only prefix.
    RoleSessionName: brokeredRoleSessionName(instanceID),
    DurationSeconds: durationSeconds,
    Tags: [
      {
        Key: brokeredTagKey,
        Value: brokeredTagValue,
      },
      {
        Key: repositoryTagKey,
        Value: repositoryPath(ownerID, repoID),
      },
    ],
  };
  // The scoped statements ARE the whole session policy: brokered
  // credentials never leave the agent's cache server, so there is no base
  // boundary to merge and no packed-policy pressure from pass-through
  // statements.
  input.Policy = JSON.stringify(policy || buildSessionPolicy(ownerID, repoID, readPrefixes, writePrefixes));
  if (input.Policy.length > maxAssumeRolePolicyChars) {
    throw new Error(`broker session policy exceeds STS plaintext limit (${input.Policy.length}/${maxAssumeRolePolicyChars} characters)`);
  }
  return input;
}

function sessionDuration(tokenExp) {
  const remaining = Math.floor(tokenExp - Date.now() / 1000);
  // STS AssumeRole floors DurationSeconds at 900, so near token expiry the
  // session may outlive the token by up to 15 minutes rather than refusing
  // to mint. Token expiry itself is enforced by JWT validation upstream.
  return Math.max(900, Math.min(sessionDurationSeconds, remaining));
}

function normalizeRoleSessionName(raw) {
  if (typeof raw !== 'string') {
    throw new Error('instance_id is invalid');
  }
  const instanceID = raw.trim();
  if (!instanceIDPattern.test(instanceID) && !isGuestID(instanceID)) {
    throw new Error('instance_id is invalid');
  }
  return instanceID;
}

// The runner role's trust and grants, and the cache bucket's policy, know
// brokered sessions by the prefix runs-on-cache-i-: a host guest's session
// is named runs-on-cache-i-host-<host id>.<hex>, so that they need not know
// guests.
function brokeredRoleSessionName(instanceID) {
  const id = normalizeRoleSessionName(instanceID);
  return `${brokeredSessionNamePrefix}${isGuestID(id) ? 'i-' : ''}${id}`;
}

function base64urlDecode(value) {
  return Buffer.from(value, 'base64url');
}

function normalizeOptionalURL(raw) {
  const value = String(raw || '').trim();
  if (value === '') {
    return '';
  }
  const parsed = new URL(value);
  if (parsed.protocol !== 'https:') {
    throw new Error('GitHub URL must use https');
  }
  return parsed.toString().replace(/\/+$/, '');
}

function bucketNameFromArn(arn) {
  const parts = arnParts(arn, 'CACHE_BUCKET_ARN');
  if (parts[2] !== 's3' || parts[5] === '') {
    throw new Error('CACHE_BUCKET_ARN is invalid');
  }
  return parts.slice(5).join(':');
}

function accountIDFromArn(arn) {
  const parts = arnParts(arn, 'RUNNER_ROLE_ARN');
  if (!/^\d{12}$/.test(parts[4])) {
    throw new Error('RUNNER_ROLE_ARN is invalid');
  }
  return parts[4];
}

function partitionFromArn(arn) {
  return arnParts(arn, 'RUNNER_ROLE_ARN')[1];
}

function roleNameFromArn(arn) {
  const marker = ':role/';
  if (typeof arn !== 'string' || !arn.includes(marker)) {
    return '';
  }
  const rolePath = arn.slice(arn.indexOf(marker) + marker.length);
  const parts = rolePath.split('/').filter(Boolean);
  return parts[parts.length - 1] || '';
}

function arnParts(arn, name) {
  if (typeof arn !== 'string') {
    throw new Error(`${name} is invalid`);
  }
  const parts = arn.split(':');
  if (parts.length < 6 || parts[0] !== 'arn' || parts[1] === '') {
    throw new Error(`${name} is invalid`);
  }
  return parts;
}

const partitionDNSSuffixes = {
  'aws-cn': 'amazonaws.com.cn',
  'aws-eusc': 'amazonaws.eu',
  'aws-iso': 'c2s.ic.gov',
  'aws-iso-b': 'sc2s.sgov.gov',
};

function stsHostnamesForRegion(partition, region) {
  const dnsSuffix = partitionDNSSuffixes[partition] || 'amazonaws.com';
  return [`sts.${region}.${dnsSuffix}`, `sts.${dnsSuffix}`];
}

module.exports = {
  handler,
  buildAssumeRoleInput,
  buildGitSessionPolicy,
  buildSessionPolicy,
  constrainAccessControls,
  gitPrefixesFor,
  defaultIssuerForEnterpriseURL,
  instanceIDFromCallerUserID,
  jobRepositoryIDs,
  loadBrokerConfig,
  normalizeAccessControls,
  normalizeCallerIdentityProof,
  normalizeEvent,
  normalizeRoleSessionName,
  prefixesFor,
  repositoryPath,
  scopeSegment,
  sessionDuration,
  setS3ClientForTesting,
  stsHostnamesForRegion,
  tokenRepositoryIDs,
  validateAllowedOwner,
  validateRuntimeToken,
  validateCallerArn,
  validateCallerIdentityProof,
};
