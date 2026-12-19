'use strict';

const crypto = require('node:crypto');
const https = require('node:https');

let sts;
let AssumeRoleCommand;
let s3;
let GetObjectCommand;
let ddb;
let PutItemCommand;

let cachedJwks;
let cachedJwksExpiresAt = 0;
let lastJwksMissRefetchAt = 0;
let cachedIdentityConfig;
let cachedIdentityConfigExpiresAt = 0;
let httpsGet = httpsGetText;
let nowMS = () => Date.now();

const defaultAnthropicJwksURL = 'https://api.anthropic.com/v1/code/.well-known/jwks.json';
const anthropicJwksURL = normalizeHTTPSURL(process.env.ANTHROPIC_JWKS_URL || defaultAnthropicJwksURL, 'ANTHROPIC_JWKS_URL');
const bucketArn = process.env.CACHE_BUCKET_ARN;
const bucketName = bucketNameFromArn(bucketArn);
const vaultTableName = String(process.env.VAULT_TABLE_NAME || '').trim();
if (vaultTableName === '') {
  throw new Error('VAULT_TABLE_NAME is required');
}
const userRoleArn = String(process.env.USER_ROLE_ARN || '').trim();
const expectedAWSPartition = partitionFromArn(userRoleArn, 'USER_ROLE_ARN');
const expectedAccountID = accountIDFromArn(userRoleArn, 'USER_ROLE_ARN');

const agentRoleArn = String(process.env.AGENT_ROLE_ARN || '').trim();
// Controller-made roles for EC2 Claude Code fleets with policies of their own:
// <stack>.<region>.agent.<env>. A stack name and a region hold no dot, so no
// other stack's role starts so, nor the stack's in another region.
const agentRoleNamePrefix = String(process.env.AGENT_ROLE_NAME_PREFIX || '').trim();
const expectedAWSRegion = process.env.AWS_REGION || process.env.AWS_DEFAULT_REGION || '';
const sessionDurationSeconds = Number(process.env.SESSION_DURATION_SECONDS || '3600');

const identityConfigObjectKey = 'agents/identity-config.json';
const jwksCacheTTLMS = 5 * 60 * 1000;
const jwksMissRefetchMinIntervalMS = 60 * 1000;
const identityConfigCacheTTLMS = 60 * 1000;
// A token for an environment the cached config lacks reads it again, at most this often.
const identityConfigRefreshMS = 5 * 1000;
const pinTTLSeconds = 8 * 24 * 60 * 60;
const userTagKey = 'runs-on-user';
const sessionTokenPrefix = 'sk-ant-cc-';
const hostedSessionTokenPrefix = 'sk-ant-si-';
const userSubPrefix = 'user:';
const agentSubPrefix = 'agent:';
const userIDPattern = /^[A-Za-z0-9_-]{1,128}$/;

async function handler(event) {
  const input = normalizeEvent(event);

  // 1. Caller proof: only an assumed session of this stack's Claude Code
  // sandbox roles can redeem a session token.
  const caller = await fetchCallerIdentity(input.caller_identity);

  // 2. Verify Anthropic's session token signature and claims.
  if (input.session_token === '') {
    throw new Error('session token is required');
  }
  const token = await validateSessionToken(input.session_token);

  // 3. Check the token's audience against this stack's configured Claude Code
  // environments (published by runs-ond to the cache bucket).
  const aud = token.payload.aud;
  const configured = (pools) => Array.isArray(aud) && aud.some((entry) => typeof entry === 'string' && pools.has(entry));
  let pools = await loadIdentityConfig();
  if (!configured(pools)) {
    pools = await loadIdentityConfig(true); // an environment added since the last read
  }
  if (pools.size === 0) {
    throw new Error('this stack runs no Claude Code environment');
  }
  if (!configured(pools)) {
    throw new Error('session token environment is not configured on this stack');
  }

  // 4. Pin this sandbox to its actor before acknowledging the pin or minting credentials
  // so an agent-session sandbox cannot later redeem a leaked user token.
  const pinOwner = token.actorKind === 'agent'
    ? `${agentSubPrefix}${token.actorID}`
    : `claude:${token.actorID}`;
  await pinSandboxToUser(caller.instanceID, pinOwner);

  if (token.actorKind === 'agent') {
    return { agent_pinned: true };
  }

  // 5. Derive the user key and optional display email (never logged).
  const user = pinOwner;
  const email = extractEmail(token.payload);

  // 6. Assume the user role tagged with runs-on-user for DynamoDB ABAC.
  const durationSeconds = sessionDuration(token.payload.exp);
  const assumed = await getSTSClient().send(new AssumeRoleCommand(buildAssumeRoleInput({
    user,
    durationSeconds,
  })));

  console.log(JSON.stringify({ msg: 'vault credentials minted', user, instance_id: caller.instanceID }));

  const response = {
    user,
    table: vaultTableName,
    region: expectedAWSRegion,
    access_key_id: assumed.Credentials.AccessKeyId,
    secret_access_key: assumed.Credentials.SecretAccessKey,
    session_token: assumed.Credentials.SessionToken,
    expiration: assumed.Credentials.Expiration.toISOString(),
  };
  if (email !== '') {
    response.email = email;
  }
  return response;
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

function getDynamoDBClient() {
  if (!ddb) {
    const awsDDB = require('@aws-sdk/client-dynamodb');
    PutItemCommand = awsDDB.PutItemCommand;
    ddb = new awsDDB.DynamoDBClient({});
  }
  return ddb;
}

// In Lambda, load the SDK and resolve the function's credentials during the
// init phase so the first vault request does not wait on module loading.
if (process.env.AWS_LAMBDA_FUNCTION_NAME) {
  for (const client of [getSTSClient(), getS3Client(), getDynamoDBClient()]) {
    client.config.credentials().catch(() => {});
  }
}

function setTestingOverrides({
  stsClient,
  assumeRoleCommand,
  s3Client,
  getObjectCommand,
  ddbClient,
  putItemCommand,
  httpsGetFn,
  nowFn,
} = {}) {
  sts = stsClient;
  AssumeRoleCommand = assumeRoleCommand;
  s3 = s3Client;
  GetObjectCommand = getObjectCommand;
  ddb = ddbClient;
  PutItemCommand = putItemCommand;
  httpsGet = httpsGetFn || httpsGetText;
  nowMS = nowFn || (() => Date.now());
  cachedJwks = undefined;
  cachedJwksExpiresAt = 0;
  lastJwksMissRefetchAt = 0;
  cachedIdentityConfig = undefined;
  cachedIdentityConfigExpiresAt = 0;
}

function normalizeEvent(event) {
  const body = typeof event === 'string' ? JSON.parse(event) : event;
  if (!body || typeof body !== 'object') {
    throw new Error('missing request body');
  }
  const sessionToken = typeof body.session_token === 'string' ? body.session_token.trim() : '';
  return {
    session_token: sessionToken,
    caller_identity: normalizeCallerIdentityProof(body.caller_identity),
  };
}

async function validateSessionToken(rawToken) {
  if (rawToken.startsWith(hostedSessionTokenPrefix)) {
    throw new Error('Anthropic-hosted session tokens are not accepted');
  }
  if (!rawToken.startsWith(sessionTokenPrefix)) {
    throw new Error('session token must start with sk-ant-cc-');
  }
  const jwt = rawToken.slice(sessionTokenPrefix.length);
  const parts = jwt.split('.');
  if (parts.length !== 3 || parts.some((part) => part === '')) {
    throw new Error('session token is not a JWT');
  }

  let header;
  let payload;
  try {
    header = JSON.parse(base64urlDecode(parts[0]).toString('utf8'));
    payload = JSON.parse(base64urlDecode(parts[1]).toString('utf8'));
  } catch {
    throw new Error('session token is not valid JSON');
  }
  if (!header || typeof header !== 'object' || !payload || typeof payload !== 'object') {
    throw new Error('session token is malformed');
  }
  if (header.alg !== 'ES256' || typeof header.kid !== 'string' || header.kid.trim() === '') {
    throw new Error('session token uses an unsupported signing algorithm');
  }

  let jwk = findJwk(await loadJwks(false), header.kid);
  if (!jwk) {
    // Refetch once on an unknown kid, rate-limited to at most once a minute so
    // invalid tokens cannot drive outbound fetches to Anthropic.
    const now = nowMS();
    if (now - lastJwksMissRefetchAt >= jwksMissRefetchMinIntervalMS) {
      lastJwksMissRefetchAt = now;
      jwk = findJwk(await loadJwks(true), header.kid);
    }
  }
  if (!jwk) {
    throw new Error('session token signing key is not trusted');
  }
  if (jwk.kty !== 'EC' || jwk.crv !== 'P-256') {
    throw new Error('session token signing key type is not supported');
  }

  let publicKey;
  try {
    publicKey = crypto.createPublicKey({ key: jwk, format: 'jwk' });
  } catch {
    throw new Error('session token signing key is invalid');
  }
  const ok = crypto.verify(
    'sha256',
    Buffer.from(`${parts[0]}.${parts[1]}`, 'utf8'),
    { key: publicKey, dsaEncoding: 'ieee-p1363' },
    base64urlDecode(parts[2]),
  );
  if (!ok) {
    throw new Error('session token signature is invalid');
  }

  if (payload.iss !== 'ccr') {
    throw new Error('session token issuer is not trusted');
  }
  const now = Math.floor(nowMS() / 1000);
  if (typeof payload.exp !== 'number' || !Number.isFinite(payload.exp) || payload.exp <= now) {
    throw new Error('session token is expired');
  }
  if (payload.nbf !== undefined && payload.nbf !== null) {
    if (typeof payload.nbf !== 'number' || !Number.isFinite(payload.nbf) || payload.nbf > now + 60) {
      throw new Error('session token is not active yet');
    }
  }
  if (payload['ccr:role'] !== 'session_worker') {
    throw new Error('session token role is not session_worker');
  }

  const sub = payload.act && typeof payload.act === 'object' ? payload.act.sub : '';
  if (typeof sub !== 'string' || sub === '') {
    throw new Error('session token has no actor subject');
  }
  let actorKind;
  let actorID;
  if (sub.startsWith(userSubPrefix)) {
    actorKind = 'user';
    actorID = sub.slice(userSubPrefix.length);
  } else if (sub.startsWith(agentSubPrefix)) {
    actorKind = 'agent';
    actorID = sub.slice(agentSubPrefix.length);
  } else {
    throw new Error('session token actor subject must name a user');
  }
  if (!userIDPattern.test(actorID)) {
    throw new Error(`session token ${actorKind} id is invalid`);
  }

  return { header, payload, actorKind, actorID };
}

function findJwk(jwks, kid) {
  return jwks.keys.find((key) => key && key.kid === kid);
}

async function loadJwks(force) {
  const now = nowMS();
  if (!force && cachedJwks && cachedJwksExpiresAt > now) {
    return cachedJwks;
  }
  const text = await httpsGet(anthropicJwksURL, 'failed to fetch Anthropic JWKS');
  let payload;
  try {
    payload = JSON.parse(text);
  } catch {
    throw new Error('Anthropic JWKS response is not valid JSON');
  }
  if (!payload || !Array.isArray(payload.keys) || payload.keys.length === 0) {
    throw new Error('Anthropic JWKS contains no keys');
  }
  cachedJwks = { keys: payload.keys };
  cachedJwksExpiresAt = now + jwksCacheTTLMS;
  return cachedJwks;
}

async function loadIdentityConfig(refresh = false) {
  const now = nowMS();
  const readAt = cachedIdentityConfigExpiresAt - identityConfigCacheTTLMS;
  if (cachedIdentityConfig !== undefined && cachedIdentityConfigExpiresAt > now && !(refresh && now - readAt >= identityConfigRefreshMS)) {
    return cachedIdentityConfig;
  }
  let output;
  try {
    output = await getS3Client().send(new GetObjectCommand({
      Bucket: bucketName,
      Key: identityConfigObjectKey,
    }));
  } catch (err) {
    const code = err && (err.name || err.Code);
    const status = err && err.$metadata && err.$metadata.httpStatusCode;
    if (code === 'NoSuchKey' || code === 'NotFound' || code === 'AccessDenied' || status === 404 || status === 403) {
      cachedIdentityConfig = new Set();
      cachedIdentityConfigExpiresAt = now + identityConfigCacheTTLMS;
      return cachedIdentityConfig;
    }
    throw new Error(`identity config object s3://${bucketName}/${identityConfigObjectKey} could not be read: ${err.message}`);
  }
  const payload = JSON.parse(await bodyToString(output.Body));
  if (!payload || typeof payload !== 'object' || Array.isArray(payload)) {
    throw new Error('identity config object must be a JSON object');
  }
  if (!Array.isArray(payload.claude_code_pools)) {
    throw new Error('identity config claude_code_pools must be an array');
  }
  const pools = new Set();
  for (const entry of payload.claude_code_pools) {
    if (typeof entry !== 'string' || entry.trim() === '') {
      throw new Error('identity config claude_code_pools entry is invalid');
    }
    pools.add(entry.trim());
  }
  cachedIdentityConfig = pools;
  cachedIdentityConfigExpiresAt = now + identityConfigCacheTTLMS;
  return cachedIdentityConfig;
}

function extractEmail(payload) {
  const candidate = (payload.act && typeof payload.act === 'object' && typeof payload.act.email === 'string' && payload.act.email.trim())
    || (typeof payload.account_email === 'string' && payload.account_email.trim())
    || '';
  return candidate.toLowerCase();
}

async function pinSandboxToUser(instanceID, user) {
  const ttl = Math.floor(nowMS() / 1000) + pinTTLSeconds;
  try {
    await getDynamoDBClient().send(new PutItemCommand({
      TableName: vaultTableName,
      Item: {
        pk: { S: `pin#${instanceID}` },
        sk: { S: 'pin' },
        user: { S: user },
        ttl: { N: String(ttl) },
      },
      ConditionExpression: 'attribute_not_exists(pk) OR #user = :user',
      ExpressionAttributeNames: { '#user': 'user' },
      ExpressionAttributeValues: { ':user': { S: user } },
    }));
  } catch (err) {
    const code = err && (err.name || err.Code);
    if (code === 'ConditionalCheckFailedException') {
      throw new Error('this sandbox serves another person');
    }
    throw new Error(`failed to pin sandbox identity: ${err.message}`);
  }
}

function buildAssumeRoleInput({ user, durationSeconds }) {
  return {
    RoleArn: userRoleArn,
    RoleSessionName: userSessionName(user),
    DurationSeconds: durationSeconds,
    Tags: [
      {
        Key: userTagKey,
        Value: user,
      },
    ],
  };
}

// The sandbox API reads the person from the session name: the function URL
// passes the caller's ARN, never its session tags. claude:<id> is
// claude.<id>, within STS's 64 characters; UserRole's trust allows only
// claude.* names, and only this broker assumes it.
const userSessionNamePattern = /^claude\.[A-Za-z0-9_-]{1,57}$/;

function userSessionName(user) {
  const name = typeof user === 'string' ? user.replace(':', '.') : '';
  if (!userSessionNamePattern.test(name)) {
    throw new Error('user key does not fit a role session name');
  }
  return name;
}

function sessionDuration(tokenExp) {
  const remaining = Math.floor(tokenExp - nowMS() / 1000);
  // STS AssumeRole floors DurationSeconds at 900.
  return Math.max(900, Math.min(sessionDurationSeconds, remaining));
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
  const url = validateCallerIdentityProof(proof).url;
  const xml = await httpsGet(url, 'failed to verify caller identity');
  const accountID = extractXMLTag(xml, 'Account');
  if (accountID !== expectedAccountID) {
    throw new Error('caller identity account does not match stack account');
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
    throw new Error('caller identity is not an assumed agent role session');
  }
  const callerRole = arn.slice(expectedPrefix.length, arn.length - instanceID.length - 1);
  const roleName = roleNameFromArn(agentRoleArn);
  const ownRole = agentRoleNamePrefix !== '' && callerRole.length > agentRoleNamePrefix.length && callerRole.startsWith(agentRoleNamePrefix);
  if (roleName === '' || (callerRole !== roleName && !ownRole)) {
    throw new Error('caller identity role does not match agent role');
  }
}

const instanceIDPattern = /^i-[A-Fa-f0-9]{8,32}$/;

function instanceIDFromCallerUserID(userID) {
  if (typeof userID !== 'string' || !/^[A-Za-z0-9+=,.@_-]+:[A-Za-z0-9.-]+$/.test(userID)) {
    throw new Error('caller identity user id is invalid');
  }
  const id = userID.slice(userID.lastIndexOf(':') + 1);
  if (!instanceIDPattern.test(id)) {
    throw new Error('caller identity user id is invalid');
  }
  return normalizeRoleSessionName(id);
}

function normalizeRoleSessionName(raw) {
  if (typeof raw !== 'string') {
    throw new Error('instance_id is invalid');
  }
  const instanceID = raw.trim();
  if (!instanceIDPattern.test(instanceID)) {
    throw new Error('instance_id is invalid');
  }
  return instanceID;
}

function extractXMLTag(xml, tag) {
  const match = String(xml).match(new RegExp(`<${tag}>([^<]+)</${tag}>`));
  if (!match) {
    throw new Error(`caller identity response is missing ${tag}`);
  }
  return match[1];
}

function base64urlDecode(value) {
  return Buffer.from(value, 'base64url');
}

function normalizeHTTPSURL(raw, name) {
  const value = String(raw || '').trim();
  const parsed = new URL(value);
  if (parsed.protocol !== 'https:') {
    throw new Error(`${name} must use https`);
  }
  return parsed.toString();
}

function bucketNameFromArn(arn) {
  const parts = arnParts(arn, 'CACHE_BUCKET_ARN');
  if (parts[2] !== 's3' || parts[5] === '') {
    throw new Error('CACHE_BUCKET_ARN is invalid');
  }
  return parts.slice(5).join(':');
}

function accountIDFromArn(arn, name) {
  const parts = arnParts(arn, name);
  if (!/^\d{12}$/.test(parts[4])) {
    throw new Error(`${name} is invalid`);
  }
  return parts[4];
}

function partitionFromArn(arn, name) {
  return arnParts(arn, name)[1];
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
  extractEmail,
  fetchCallerIdentity,
  instanceIDFromCallerUserID,
  loadIdentityConfig,
  loadJwks,
  normalizeCallerIdentityProof,
  normalizeEvent,
  normalizeRoleSessionName,
  userSessionName,
  pinSandboxToUser,
  sessionDuration,
  setTestingOverrides,
  stsHostnamesForRegion,
  validateCallerArn,
  validateCallerIdentityProof,
  validateSessionToken,
};
