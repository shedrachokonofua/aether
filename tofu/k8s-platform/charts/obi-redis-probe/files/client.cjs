'use strict';

const fs = require('node:fs');
const https = require('node:https');
const { createRequire } = require('node:module');
const net = require('node:net');
const path = require('node:path');

const PROBE_NAME = 'obi-redis';
const REQUIRED_IOREDIS_VERSION = '6.0.0';
const MAX_RECORD_BYTES = 4096;
const MAX_REASON_LENGTH = 512;
const PREPOPULATE_KEY_COUNT = 100;
const PHASE_CALL_COUNT = 50;
const MIN_OP_MSG_LENGTH = 26;
const MAX_OP_MSG_LENGTH = 16777216;
const OP_MSG_CODE = 2013;
const MONGO_DB_NAME = 'probe_control';
const MONGO_FIND_COLLECTION = 'probe_nonexistent';
const DEFAULT_HTTPS_URL = 'https://obi-redis-probe-https.obi-redis-probe.svc.cluster.local:8443/';
const DEFAULT_MONGO_HOST = 'obi-redis-probe-mongo.obi-redis-probe.svc.cluster.local';
const DEFAULT_MONGO_PORT = 27017;
const DEFAULT_REDIS_URLS = {
  sidecar: 'redis://127.0.0.1:6379',
  separate: 'redis://obi-redis-probe-redis.obi-redis-probe.svc.cluster.local:6379',
};
const PHASES = [
  'redis-fresh',
  'redis-reused',
  'mixed-fresh',
  'mixed-reused',
  'mongo-control',
];

const useTestTiming = process.env.PROBE_TEST_TIMING === '1';
const TIMING = useTestTiming
  ? {
      readinessPollMs: 500,
      readinessLimitMs: 5000,
      readinessLimitSeconds: 5,
      waitAfterReadyMs: 1000,
      gapBetweenPhasesMs: 500,
      mongoCallTimeoutMs: 5000,
      readinessAttemptTimeoutMs: 4000,
      phaseCallTimeoutMs: 5000,
    }
  : {
      readinessPollMs: 5000,
      readinessLimitMs: 600000,
      readinessLimitSeconds: 600,
      waitAfterReadyMs: 120000,
      gapBetweenPhasesMs: 60000,
      mongoCallTimeoutMs: 5000,
      readinessAttemptTimeoutMs: 4000,
      phaseCallTimeoutMs: 5000,
    };

const TOPOLOGY = process.env.TOPOLOGY || 'sidecar';
const REDIS_URL = process.env.REDIS_URL || DEFAULT_REDIS_URLS[TOPOLOGY] || DEFAULT_REDIS_URLS.sidecar;
const MONGO_HOST = process.env.MONGO_HOST || DEFAULT_MONGO_HOST;
const MONGO_PORT = Number(process.env.MONGO_PORT || DEFAULT_MONGO_PORT);
const HTTPS_URL = process.env.HTTPS_URL || DEFAULT_HTTPS_URL;
const IOREDIS_REQUIRE_FROM = process.env.PROBE_IOREDIS_REQUIRE || '/app/package.json';

let fatalHandled = false;
let allPhasesLogged = false;
let nextRequestId = 1;

function normalizeReason(reason) {
  let text = '';
  if (reason instanceof Error) {
    text = reason.message || reason.name;
  } else if (reason !== null && reason !== undefined) {
    text = String(reason);
  }
  text = text.replace(/\s+/g, ' ').trim();
  if (text.length === 0) {
    return 'unknown error';
  }
  if (text.length > MAX_REASON_LENGTH) {
    return text.slice(0, MAX_REASON_LENGTH);
  }
  return text;
}

function writeRecord(record, callback) {
  const line = `${JSON.stringify(record)}\n`;
  if (Buffer.byteLength(line, 'utf8') >= MAX_RECORD_BYTES) {
    throw new Error(`record exceeds ${MAX_RECORD_BYTES} bytes`);
  }
  process.stdout.write(line, callback);
}

function failAndExit(reason) {
  if (allPhasesLogged || fatalHandled) {
    return;
  }
  fatalHandled = true;
  const record = {
    at: new Date().toISOString(),
    event: 'failure',
    probe: PROBE_NAME,
    reason: normalizeReason(reason),
    topology: TOPOLOGY,
  };
  const line = `${JSON.stringify(record)}\n`;
  process.stdout.write(line, () => {
    process.exit(1);
  });
}

process.on('uncaughtException', (err) => {
  failAndExit(`uncaughtException: ${err && err.message ? err.message : String(err)}`);
});

process.on('unhandledRejection', (reason) => {
  failAndExit(`unhandledRejection: ${reason && reason.message ? reason.message : String(reason)}`);
});

function formatError(err) {
  if (err instanceof Error) {
    if (err.code && err.message && !err.message.includes(err.code)) {
      return `${err.code} ${err.message}`;
    }
    return err.message || err.code || err.name;
  }
  return String(err);
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function withTimeout(promise, ms, label) {
  return new Promise((resolve, reject) => {
    let settled = false;
    const timer = setTimeout(() => {
      if (settled) {
        return;
      }
      settled = true;
      reject(new Error(`${label} timeout after ${ms}ms`));
    }, ms);
    promise.then(
      (value) => {
        if (settled) {
          return;
        }
        settled = true;
        clearTimeout(timer);
        resolve(value);
      },
      (err) => {
        if (settled) {
          return;
        }
        settled = true;
        clearTimeout(timer);
        reject(err);
      },
    );
  });
}

function resolveIoredisPackage(targetRequire) {
  try {
    return targetRequire('ioredis/package.json');
  } catch (err) {
    if (!err || err.code !== 'ERR_PACKAGE_PATH_NOT_EXPORTED') {
      throw err;
    }
    const entryPath = targetRequire.resolve('ioredis');
    let dir = path.dirname(entryPath);
    while (true) {
      const candidate = path.join(dir, 'package.json');
      if (fs.existsSync(candidate)) {
        const pkg = JSON.parse(fs.readFileSync(candidate, 'utf8'));
        if (pkg && pkg.name === 'ioredis') {
          return pkg;
        }
      }
      const parent = path.dirname(dir);
      if (parent === dir) {
        throw err;
      }
      dir = parent;
    }
  }
}

function loadAndVerifyIoredis() {
  const targetRequire = createRequire(IOREDIS_REQUIRE_FROM);
  let pkg;
  try {
    pkg = resolveIoredisPackage(targetRequire);
  } catch (err) {
    failAndExit(`ioredis version check failed: expected ${REQUIRED_IOREDIS_VERSION}, got unreadable (${formatError(err)})`);
    return null;
  }
  const actualVersion = pkg && typeof pkg.version === 'string' ? pkg.version : 'unknown';
  if (actualVersion !== REQUIRED_IOREDIS_VERSION) {
    failAndExit(`ioredis version mismatch: required ${REQUIRED_IOREDIS_VERSION}, found ${actualVersion}`);
    return null;
  }
  const mod = targetRequire('ioredis');
  const Redis = typeof mod === 'function' ? mod : mod && (mod.Redis || mod.default);
  if (typeof Redis !== 'function') {
    failAndExit(`ioredis constructor not found for version ${actualVersion}`);
    return null;
  }
  return { Redis, ioredisVersion: actualVersion };
}

function logRedisError(err) {
  process.stderr.write(`redis error: ${formatError(err)}\n`);
}

function createPhaseRedisClient(Redis) {
  const client = new Redis(REDIS_URL);
  client.on('error', logRedisError);
  return client;
}

function encodeCString(text) {
  const bytes = Buffer.from(text, 'utf8');
  const out = Buffer.allocUnsafe(bytes.length + 1);
  bytes.copy(out, 0);
  out[bytes.length] = 0x00;
  return out;
}

function encodeBsonDocument(fields) {
  const parts = [];
  let bodyLength = 0;

  for (const field of fields) {
    const keyBuf = encodeCString(field.key);
    if (field.type === 'int32') {
      const valueBuf = Buffer.allocUnsafe(4);
      valueBuf.writeInt32LE(field.value, 0);
      parts.push(Buffer.from([0x10]), keyBuf, valueBuf);
      bodyLength += 1 + keyBuf.length + 4;
    } else if (field.type === 'string') {
      const strBuf = Buffer.from(field.value, 'utf8');
      const lenBuf = Buffer.allocUnsafe(4);
      lenBuf.writeInt32LE(strBuf.length + 1, 0);
      parts.push(Buffer.from([0x02]), keyBuf, lenBuf, strBuf, Buffer.from([0x00]));
      bodyLength += 1 + keyBuf.length + 4 + strBuf.length + 1;
    } else {
      throw new Error(`unsupported BSON encode type: ${field.type}`);
    }
  }

  const totalLength = 4 + bodyLength + 1;
  const doc = Buffer.allocUnsafe(totalLength);
  doc.writeInt32LE(totalLength, 0);
  let offset = 4;
  for (const part of parts) {
    part.copy(doc, offset);
    offset += part.length;
  }
  doc[offset] = 0x00;
  return doc;
}

function buildOpMsgFrame(requestId, doc) {
  const messageLength = 16 + 4 + 1 + doc.length;
  const frame = Buffer.allocUnsafe(messageLength);
  frame.writeInt32LE(messageLength, 0);
  frame.writeInt32LE(requestId, 4);
  frame.writeInt32LE(0, 8);
  frame.writeInt32LE(OP_MSG_CODE, 12);
  frame.writeUInt32LE(0, 16);
  frame.writeUInt8(0x00, 20);
  doc.copy(frame, 21);
  return frame;
}

function parseTopLevelOk(buf, start, end) {
  if (start + 5 > end) {
    throw new Error('BSON document too short');
  }
  const docLen = buf.readInt32LE(start);
  const docEnd = start + docLen;
  if (docLen < 5 || docEnd > end) {
    throw new Error(`invalid BSON document length: ${docLen}`);
  }
  if (buf[docEnd - 1] !== 0x00) {
    throw new Error('missing BSON document terminator');
  }

  let pos = start + 4;
  let foundOk = false;
  let okIsOne = false;

  while (pos < docEnd - 1) {
    const type = buf.readUInt8(pos);
    pos += 1;

    const keyEnd = buf.indexOf(0x00, pos);
    if (keyEnd === -1 || keyEnd >= docEnd) {
      throw new Error('unterminated BSON element key');
    }
    const key = buf.toString('utf8', pos, keyEnd);
    pos = keyEnd + 1;

    switch (type) {
      case 0x01: { // double
        if (pos + 8 > docEnd - 1) {
          throw new Error('truncated BSON double');
        }
        const value = buf.readDoubleLE(pos);
        pos += 8;
        if (key === 'ok') {
          foundOk = true;
          okIsOne = value === 1;
        }
        break;
      }
      case 0x02: { // UTF-8 string
        if (pos + 4 > docEnd - 1) {
          throw new Error('truncated BSON string length');
        }
        const strLen = buf.readInt32LE(pos);
        pos += 4;
        if (strLen < 1 || pos + strLen > docEnd - 1) {
          throw new Error('invalid BSON string length');
        }
        pos += strLen;
        if (key === 'ok') {
          foundOk = true;
          okIsOne = false;
        }
        break;
      }
      case 0x03: // embedded document
      case 0x04: { // array
        if (pos + 4 > docEnd - 1) {
          throw new Error('truncated BSON nested document length');
        }
        const nestedLen = buf.readInt32LE(pos);
        if (nestedLen < 5 || pos + nestedLen > docEnd - 1) {
          throw new Error('invalid BSON nested document length');
        }
        pos += nestedLen;
        if (key === 'ok') {
          foundOk = true;
          okIsOne = false;
        }
        break;
      }
      case 0x05: { // binary
        if (pos + 4 > docEnd - 1) {
          throw new Error('truncated BSON binary length');
        }
        const binLen = buf.readInt32LE(pos);
        pos += 4;
        if (binLen < 0 || pos + 1 + binLen > docEnd - 1) {
          throw new Error('invalid BSON binary length');
        }
        pos += 1 + binLen;
        if (key === 'ok') {
          foundOk = true;
          okIsOne = false;
        }
        break;
      }
      case 0x08: { // boolean
        if (pos + 1 > docEnd - 1) {
          throw new Error('truncated BSON boolean');
        }
        pos += 1;
        if (key === 'ok') {
          foundOk = true;
          okIsOne = false;
        }
        break;
      }
      case 0x0a: { // null
        if (key === 'ok') {
          foundOk = true;
          okIsOne = false;
        }
        break;
      }
      case 0x10: { // int32
        if (pos + 4 > docEnd - 1) {
          throw new Error('truncated BSON int32');
        }
        const value = buf.readInt32LE(pos);
        pos += 4;
        if (key === 'ok') {
          foundOk = true;
          okIsOne = value === 1;
        }
        break;
      }
      case 0x11: { // timestamp
        if (pos + 8 > docEnd - 1) {
          throw new Error('truncated BSON timestamp');
        }
        pos += 8;
        if (key === 'ok') {
          foundOk = true;
          okIsOne = false;
        }
        break;
      }
      case 0x12: { // int64
        if (pos + 8 > docEnd - 1) {
          throw new Error('truncated BSON int64');
        }
        const value = buf.readBigInt64LE(pos);
        pos += 8;
        if (key === 'ok') {
          foundOk = true;
          okIsOne = value === 1n;
        }
        break;
      }
      default:
        throw new Error(`unsupported BSON type 0x${type.toString(16)}`);
    }
  }

  if (pos !== docEnd - 1) {
    throw new Error('BSON element parsing did not end at document terminator');
  }

  return foundOk && okIsOne;
}

function sendMongoCommand(fields, timeoutMs) {
  const requestId = nextRequestId;
  nextRequestId += 1;
  const doc = encodeBsonDocument(fields);
  const frame = buildOpMsgFrame(requestId, doc);

  return new Promise((resolve, reject) => {
    let settled = false;
    let buffer = Buffer.alloc(0);
    let expectedLength = null;

    const socket = net.createConnection({
      host: MONGO_HOST,
      port: MONGO_PORT,
    });

    const finish = (err) => {
      if (settled) {
        return;
      }
      settled = true;
      clearTimeout(timer);
      socket.destroy();
      if (err) {
        reject(err);
      } else {
        resolve();
      }
    };

    const timer = setTimeout(() => {
      finish(new Error(`mongo timeout after ${timeoutMs}ms`));
    }, timeoutMs);

    socket.on('error', (err) => {
      finish(err);
    });

    socket.on('connect', () => {
      socket.write(frame);
    });

    socket.on('data', (chunk) => {
      buffer = buffer.length === 0 ? chunk : Buffer.concat([buffer, chunk]);
      if (expectedLength === null && buffer.length >= 4) {
        expectedLength = buffer.readInt32LE(0);
        if (expectedLength < MIN_OP_MSG_LENGTH || expectedLength > MAX_OP_MSG_LENGTH) {
          finish(new Error(`invalid OP_MSG reply length: ${expectedLength}`));
          return;
        }
      }
      if (expectedLength === null || buffer.length < expectedLength) {
        return;
      }

      const responseTo = buffer.readInt32LE(8);
      const opCode = buffer.readInt32LE(12);
      const flagBits = buffer.readUInt32LE(16);
      const kind = buffer.readUInt8(20);

      if (opCode !== OP_MSG_CODE) {
        finish(new Error(`unexpected OP_MSG opCode: ${opCode}`));
        return;
      }
      if (responseTo !== requestId) {
        finish(new Error(`OP_MSG responseTo mismatch: expected ${requestId}, got ${responseTo}`));
        return;
      }
      if ((flagBits & 0x2) !== 0) {
        finish(new Error(`OP_MSG flagBits has bit 0x2 set: ${flagBits}`));
        return;
      }
      if (kind !== 0) {
        finish(new Error(`unexpected OP_MSG section kind: ${kind}`));
        return;
      }

      let ok = false;
      try {
        ok = parseTopLevelOk(buffer, 21, expectedLength);
      } catch (err) {
        finish(err);
        return;
      }
      if (!ok) {
        finish(new Error('OP_MSG reply ok is not 1'));
        return;
      }
      finish(null);
    });

    socket.on('end', () => {
      finish(new Error('mongo socket closed before full reply'));
    });

    socket.on('close', () => {
      finish(new Error('mongo socket closed before reply'));
    });
  });
}

function mongoPing(timeoutMs) {
  return sendMongoCommand(
    [
      { type: 'int32', key: 'ping', value: 1 },
      { type: 'string', key: '$db', value: MONGO_DB_NAME },
    ],
    timeoutMs,
  );
}

function mongoFind(timeoutMs) {
  return sendMongoCommand(
    [
      { type: 'string', key: 'find', value: MONGO_FIND_COLLECTION },
      { type: 'string', key: '$db', value: MONGO_DB_NAME },
    ],
    timeoutMs,
  );
}

function httpsGetOk(timeoutMs) {
  return new Promise((resolve, reject) => {
    let settled = false;
    const finish = (err) => {
      if (settled) {
        return;
      }
      settled = true;
      clearTimeout(timer);
      if (err) {
        reject(err);
      } else {
        resolve();
      }
    };

    const req = https.get(
      HTTPS_URL,
      {
        rejectUnauthorized: false,
      },
      (res) => {
        const chunks = [];
        res.on('data', (chunk) => chunks.push(chunk));
        res.on('error', (err) => finish(err));
        res.on('end', () => {
          const body = Buffer.concat(chunks).toString('utf8');
          if (res.statusCode !== 200) {
            finish(new Error(`https status ${res.statusCode}`));
            return;
          }
          if (body !== 'ok') {
            finish(new Error(`https unexpected body: ${JSON.stringify(body)}`));
            return;
          }
          finish(null);
        });
      },
    );

    const timer = setTimeout(() => {
      req.destroy(new Error(`https timeout after ${timeoutMs}ms`));
    }, timeoutMs);

    req.on('error', (err) => {
      finish(err);
    });
  });
}

async function checkRedisReady(Redis) {
  const client = new Redis(REDIS_URL, {
    connectTimeout: 3000,
    maxRetriesPerRequest: 1,
  });
  client.on('error', () => {});
  try {
    const pingPromise = client.ping();
    pingPromise.catch(() => {});
    const reply = await withTimeout(pingPromise, TIMING.readinessAttemptTimeoutMs, 'redis ping');
    if (reply !== 'PONG') {
      throw new Error(`unexpected PING reply: ${String(reply)}`);
    }
  } finally {
    client.disconnect();
  }
}

async function waitForReadiness(Redis) {
  const deadline = Date.now() + TIMING.readinessLimitMs;
  const lastErrors = {
    redis: 'not attempted',
    mongo: 'not attempted',
    https: 'not attempted',
  };
  const ready = {
    redis: false,
    mongo: false,
    https: false,
  };

  while (true) {
    const remainingBefore = deadline - Date.now();
    const attemptTimeout = Math.max(100, Math.min(TIMING.readinessAttemptTimeoutMs, remainingBefore));

    await Promise.all([
      (async () => {
        try {
          await withTimeout(checkRedisReady(Redis), attemptTimeout, 'redis');
          ready.redis = true;
          lastErrors.redis = '';
        } catch (err) {
          ready.redis = false;
          lastErrors.redis = formatError(err);
        }
      })(),
      (async () => {
        try {
          await mongoPing(attemptTimeout);
          ready.mongo = true;
          lastErrors.mongo = '';
        } catch (err) {
          ready.mongo = false;
          lastErrors.mongo = formatError(err);
        }
      })(),
      (async () => {
        try {
          await httpsGetOk(attemptTimeout);
          ready.https = true;
          lastErrors.https = '';
        } catch (err) {
          ready.https = false;
          lastErrors.https = formatError(err);
        }
      })(),
    ]);

    if (ready.redis && ready.mongo && ready.https) {
      return;
    }

    const remaining = deadline - Date.now();
    if (remaining <= 0) {
      const details = [];
      if (!ready.redis) {
        details.push(`redis ${lastErrors.redis}`);
      }
      if (!ready.mongo) {
        details.push(`mongo ${lastErrors.mongo}`);
      }
      if (!ready.https) {
        details.push(`https ${lastErrors.https}`);
      }
      throw new Error(`readiness timeout after ${TIMING.readinessLimitSeconds}s: ${details.join('; ')}`);
    }

    await sleep(Math.min(TIMING.readinessPollMs, remaining));
  }
}

async function prepopulateRedis(Redis) {
  const expectedValues = new Map();
  const client = createPhaseRedisClient(Redis);
  try {
    for (let i = 0; i < PREPOPULATE_KEY_COUNT; i += 1) {
      const key = `key_${i}`;
      const value = `probe_value_${i}`;
      const setPromise = client.set(key, value);
      setPromise.catch(() => {});
      await withTimeout(setPromise, TIMING.phaseCallTimeoutMs, `redis SET ${key}`);
      expectedValues.set(key, value);
    }
  } catch (err) {
    throw new Error(`pre-populate failed: ${formatError(err)}`);
  } finally {
    client.disconnect();
  }
  return expectedValues;
}

async function redisGetMatches(client, key, expectedValue) {
  try {
    const getPromise = client.get(key);
    getPromise.catch(() => {});
    const reply = await withTimeout(getPromise, TIMING.phaseCallTimeoutMs, `redis GET ${key}`);
    return reply === expectedValue;
  } catch (_) {
    return false;
  }
}

async function runPhase(phase, Redis, expectedValues) {
  const startedAt = new Date().toISOString();
  let attempted = 0;
  let ok = 0;
  let failed = 0;
  let redisAttempted = 0;
  let redisOk = 0;

  let reusedClient = null;
  if (phase === 'redis-reused' || phase === 'mixed-reused') {
    reusedClient = createPhaseRedisClient(Redis);
  }

  for (let i = 0; i < PHASE_CALL_COUNT; i += 1) {
    if (phase === 'mongo-control') {
      attempted += 1;
      try {
        await mongoFind(TIMING.mongoCallTimeoutMs);
        ok += 1;
      } catch (_) {
        failed += 1;
      }
      continue;
    }

    const key = `key_${i}`;
    const expectedValue = expectedValues.get(key);
    const isFresh = phase === 'redis-fresh' || phase === 'mixed-fresh';
    const isMixed = phase === 'mixed-fresh' || phase === 'mixed-reused';
    const client = isFresh ? createPhaseRedisClient(Redis) : reusedClient;

    let getOk = false;
    try {
      getOk = await redisGetMatches(client, key, expectedValue);
    } finally {
      if (isFresh) {
        client.disconnect();
      }
    }

    attempted += 1;
    redisAttempted += 1;
    if (getOk) {
      ok += 1;
      redisOk += 1;
    } else {
      failed += 1;
    }

    if (isMixed) {
      attempted += 1;
      try {
        await httpsGetOk(TIMING.phaseCallTimeoutMs);
        ok += 1;
      } catch (_) {
        failed += 1;
      }
    }
  }

  const endedAt = new Date().toISOString();
  if (reusedClient !== null) {
    reusedClient.disconnect();
  }

  writeRecord({
    attempted,
    endedAt,
    failed,
    ok,
    phase,
    probe: PROBE_NAME,
    redisAttempted,
    redisOk,
    startedAt,
    topology: TOPOLOGY,
  });
}

async function main() {
  if (TOPOLOGY !== 'sidecar' && TOPOLOGY !== 'separate') {
    failAndExit(`invalid TOPOLOGY: ${TOPOLOGY}`);
    return;
  }
  if (!Number.isInteger(MONGO_PORT) || MONGO_PORT < 1 || MONGO_PORT > 65535) {
    failAndExit(`invalid MONGO_PORT: ${process.env.MONGO_PORT}`);
    return;
  }

  const loaded = loadAndVerifyIoredis();
  if (!loaded) {
    return;
  }
  const { Redis, ioredisVersion } = loaded;

  writeRecord({
    event: 'start',
    ioredisVersion,
    nodeVersion: process.version,
    pid: process.pid,
    probe: PROBE_NAME,
    redisUrl: REDIS_URL,
    topology: TOPOLOGY,
  });

  await waitForReadiness(Redis);
  const expectedValues = await prepopulateRedis(Redis);
  await sleep(TIMING.waitAfterReadyMs);

  for (let i = 0; i < PHASES.length; i += 1) {
    if (i > 0) {
      await sleep(TIMING.gapBetweenPhasesMs);
    }
    await runPhase(PHASES[i], Redis, expectedValues);
  }

  allPhasesLogged = true;
  setInterval(() => {}, 60 * 60 * 1000);
}

main().catch((err) => {
  failAndExit(formatError(err));
});
