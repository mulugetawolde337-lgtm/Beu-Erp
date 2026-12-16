export interface EncryptedBackupEnvelope {
  format: 'BEU_ERP_ENC_BACKUP_V1';
  algorithm: 'RSA-OAEP-SHA256+AES-256-GCM';
  createdAt: string;
  filename: string;
  payloadSha256: string;
  encryptedKeyB64: string;
  ivB64: string;
  ciphertextB64: string;
  counts?: Record<string, number>;
  totalsEtb?: Record<string, number>;
}

function getSubtleCrypto(): SubtleCrypto {
  const cryptoObj = globalThis.crypto;
  if (!cryptoObj?.subtle) {
    throw new Error('WEB_CRYPTO_UNAVAILABLE');
  }
  return cryptoObj.subtle;
}

function bytesToBase64(bytes: Uint8Array): string {
  if (typeof Buffer !== 'undefined') {
    return Buffer.from(bytes).toString('base64');
  }
  let binary = '';
  const chunk = 0x8000;
  for (let i = 0; i < bytes.length; i += chunk) {
    binary += String.fromCharCode(...bytes.subarray(i, i + chunk));
  }
  return btoa(binary);
}

function base64ToBytes(b64: string): Uint8Array {
  if (typeof Buffer !== 'undefined') {
    return new Uint8Array(Buffer.from(b64, 'base64'));
  }
  const binary = atob(b64);
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    out[i] = binary.charCodeAt(i);
  }
  return out;
}

function toArrayBuffer(bytes: Uint8Array): ArrayBuffer {
  const copy = new Uint8Array(bytes.byteLength);
  copy.set(bytes);
  return copy.buffer;
}

function formatPem(label: 'PUBLIC KEY' | 'PRIVATE KEY', derBytes: Uint8Array): string {
  const b64 = bytesToBase64(derBytes);
  const lines = b64.match(/.{1,64}/g) ?? [b64];
  return `-----BEGIN ${label}-----\n${lines.join('\n')}\n-----END ${label}-----`;
}

function parsePem(pem: string, expectedLabel: 'PUBLIC KEY' | 'PRIVATE KEY'): Uint8Array {
  const normalized = pem.trim();
  if (!normalized.includes(`BEGIN ${expectedLabel}`) || !normalized.includes(`END ${expectedLabel}`)) {
    throw new Error(`INVALID_${expectedLabel.replace(/\s+/g, '_')}_PEM`);
  }
  const body = normalized
    .replace(/-----BEGIN [A-Z ]+-----/g, '')
    .replace(/-----END [A-Z ]+-----/g, '')
    .replace(/\s+/g, '');
  if (!body) {
    throw new Error(`EMPTY_${expectedLabel.replace(/\s+/g, '_')}_PEM`);
  }
  return base64ToBytes(body);
}

export async function sha256Hex(text: string): Promise<string> {
  const subtle = getSubtleCrypto();
  const data = new TextEncoder().encode(text);
  const digest = await subtle.digest('SHA-256', toArrayBuffer(data));
  return Array.from(new Uint8Array(digest))
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('');
}

/**
 * Generates an RSA-2048 OAEP keypair in browser RAM.
 * Public key PEM can be saved in Postgres settings; Private key PEM must ONLY
 * be downloaded offline by super_admin and never persisted by the app.
 */
export async function generateRsaBackupKeyPair(): Promise<{
  publicKeyPem: string;
  privateKeyPem: string;
}> {
  const subtle = getSubtleCrypto();
  const pair = await subtle.generateKey(
    {
      name: 'RSA-OAEP',
      modulusLength: 2048,
      publicExponent: new Uint8Array([1, 0, 1]),
      hash: 'SHA-256',
    },
    true,
    ['encrypt', 'decrypt'],
  );

  const spki = await subtle.exportKey('spki', pair.publicKey);
  const pkcs8 = await subtle.exportKey('pkcs8', pair.privateKey);
  return {
    publicKeyPem: formatPem('PUBLIC KEY', new Uint8Array(spki)),
    privateKeyPem: formatPem('PRIVATE KEY', new Uint8Array(pkcs8)),
  };
}

export function buildDatedBackupFilename(date = new Date()): string {
  const iso = date.toISOString().replace(/[:.]/g, '-').slice(0, 19);
  return `beu-erp-backup-${iso}Z.enc.json`;
}

export async function encryptBackupWithPublicKey(params: {
  payload: unknown;
  publicKeyPem: string;
  filename?: string;
  counts?: Record<string, number>;
  totalsEtb?: Record<string, number>;
}): Promise<EncryptedBackupEnvelope> {
  const subtle = getSubtleCrypto();
  const spkiBytes = parsePem(params.publicKeyPem, 'PUBLIC KEY');

  const rsaPublicKey = await subtle.importKey(
    'spki',
    toArrayBuffer(spkiBytes),
    { name: 'RSA-OAEP', hash: 'SHA-256' },
    false,
    ['encrypt'],
  );

  const jsonStr = JSON.stringify(params.payload);
  const payloadSha256 = await sha256Hex(jsonStr);
  const plaintextBytes = new TextEncoder().encode(jsonStr);

  const aesKey = await subtle.generateKey(
    { name: 'AES-GCM', length: 256 },
    true,
    ['encrypt', 'decrypt'],
  );
  const rawAesKey = await subtle.exportKey('raw', aesKey);
  const iv = globalThis.crypto.getRandomValues(new Uint8Array(12));

  const ciphertextBuf = await subtle.encrypt(
    { name: 'AES-GCM', iv: toArrayBuffer(iv) },
    aesKey,
    toArrayBuffer(plaintextBytes),
  );

  const wrappedKeyBuf = await subtle.encrypt(
    { name: 'RSA-OAEP' },
    rsaPublicKey,
    rawAesKey,
  );

  return {
    format: 'BEU_ERP_ENC_BACKUP_V1',
    algorithm: 'RSA-OAEP-SHA256+AES-256-GCM',
    createdAt: new Date().toISOString(),
    filename: params.filename ?? buildDatedBackupFilename(),
    payloadSha256,
    encryptedKeyB64: bytesToBase64(new Uint8Array(wrappedKeyBuf)),
    ivB64: bytesToBase64(iv),
    ciphertextB64: bytesToBase64(new Uint8Array(ciphertextBuf)),
    counts: params.counts,
    totalsEtb: params.totalsEtb,
  };
}

export async function decryptBackupEnvelope<T = Record<string, unknown>>(params: {
  envelope: EncryptedBackupEnvelope;
  privateKeyPem: string;
}): Promise<{ payload: T; verifiedSha256: boolean }> {
  const { envelope, privateKeyPem } = params;
  if (!envelope || envelope.format !== 'BEU_ERP_ENC_BACKUP_V1') {
    throw new Error('INVALID_ENCRYPTED_BACKUP_ENVELOPE');
  }

  const subtle = getSubtleCrypto();
  const pkcs8Bytes = parsePem(privateKeyPem, 'PRIVATE KEY');

  const rsaPrivateKey = await subtle.importKey(
    'pkcs8',
    toArrayBuffer(pkcs8Bytes),
    { name: 'RSA-OAEP', hash: 'SHA-256' },
    false,
    ['decrypt'],
  );

  const wrappedKeyBytes = base64ToBytes(envelope.encryptedKeyB64);
  const rawAesBuf = await subtle.decrypt(
    { name: 'RSA-OAEP' },
    rsaPrivateKey,
    toArrayBuffer(wrappedKeyBytes),
  );

  const aesKey = await subtle.importKey(
    'raw',
    rawAesBuf,
    { name: 'AES-GCM', length: 256 },
    false,
    ['decrypt'],
  );

  const ivBytes = base64ToBytes(envelope.ivB64);
  const cipherBytes = base64ToBytes(envelope.ciphertextB64);
  const plaintextBuf = await subtle.decrypt(
    { name: 'AES-GCM', iv: toArrayBuffer(ivBytes) },
    aesKey,
    toArrayBuffer(cipherBytes),
  );

  const jsonStr = new TextDecoder().decode(plaintextBuf);
  const actualHash = await sha256Hex(jsonStr);
  const payload = JSON.parse(jsonStr) as T;
  return {
    payload,
    verifiedSha256: actualHash === envelope.payloadSha256,
  };
}
