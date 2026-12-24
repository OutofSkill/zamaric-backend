// Pakete
import { createLocalJWKSet, jwtVerify, type JSONWebKeySet, type JWTPayload } from "jose";

// Eigene Dateien
import { scanMp3Bitrates } from "./mp3_bitrate_scan.js";
import { isApprovedPayload } from "./token_approval.js";

// Konfiguration
interface Env {
  AUDIO: R2Bucket; // R2-Bucket für Playbacks und Einzähler
  SHEET_MUSIC: R2Bucket; // R2-Bucket für Noten
  SUPABASE_URL: string; // Basis-URL von Supabase
  SUPABASE_PUBLISHABLE_KEY: string; // Publishable Key für Anfragen an Supabase
  SIGNING_SECRET: string; // Secret für die HMAC-Signaturen
}

const maximumSignatureValiditySeconds = 12 * 60 * 60; // Längste Gültigkeit einer Signatur
const maximumPathsPerRequest = 100; // Höchstzahl an Pfaden pro Anfrage
const maximumJsonBodyBytes = 64 * 1024; // Größte erlaubte JSON-Anfrage in Bytes
const maximumAudioUploadBytes = 30 * 1024 * 1024; // Größte MP3 beim Hochladen, wird zum Prüfen ganz gelesen
const maximumPathLength = 512; // Längster erlaubter Pfad in Zeichen
const listPageSize = 1000; // Seitengröße beim Auflisten eines Buckets
const signaturePattern = /^[0-9a-f]{64}$/; // Format einer Signatur aus 64 Hex-Zeichen
const sha256Pattern = /^[0-9a-f]{64}$/; // Format einer SHA-256-Prüfsumme
const sha256Header = "X-Content-SHA256"; // Header mit der Prüfsumme beim Hochladen
const storageHealthPath = "health-check"; // Pfad für den Health-Check des Speichers
const uploadTypes: Record<string, { pattern: RegExp; contentType: string }> = { // Dateinamensmuster und Content-Type je Bucket
  audio: {
    pattern: /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.mp3$/,
    contentType: "audio/mpeg",
  },
  sheet_music: {
    pattern: /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.pdf$/,
    contentType: "application/pdf",
  },
};
const keySetLifetimeMilliseconds = 10 * 60 * 1000; // Cache-Dauer des Schlüsselsatzes
const keySetReloadCooldownMilliseconds = 30 * 1000; // Mindestabstand zwischen zwei Neuladungen
const fetchTimeoutMilliseconds = 10 * 1000; // Timeout für Anfragen an Supabase
const storageHealthLifetimeMilliseconds = 30 * 1000; // Cache-Dauer eines erfolgreichen Speicher-Checks
const signatureClockSkewSeconds = 60; // Toleranz für abweichende Uhren
const userAgent = "zamaric-storage-worker/1.0"; // User-Agent für Anfragen an Supabase
const keySetUnavailableRejection = "key_set_unavailable"; // Ablehnungsgrund bei nicht ladbarem Schlüsselsatz
const notApprovedRejection = "not_approved"; // Ablehnungsgrund bei Token ohne Freischaltung

// Zwischenspeicher
let keySet: ReturnType<typeof createLocalJWKSet> | undefined; // Gecachter öffentlicher Schlüsselsatz von Supabase
let keySetUrl: string | undefined; // URL, von der keySet geladen wurde
let keySetLoadedAt = 0; // Ladezeitpunkt von keySet in Millisekunden
let storageHealthCheckedAt = 0; // Zeitpunkt des letzten erfolgreichen Speicher-Checks
let signingKey: CryptoKey | undefined; // Gecachter HMAC-Schlüssel für Signaturen
let signingKeySecret: string | undefined; // Secret, aus dem signingKey erzeugt wurde

// Routen
export default {
  async fetch(request: Request, env: Env, context: ExecutionContext): Promise<Response> {
    const url = new URL(request.url);
    if (url.pathname === "/health") {
      if (request.method !== "GET" && request.method !== "HEAD") {
        return createErrorResponse(405, "Nur GET und HEAD");
      }
      return new Response(
        request.method === "HEAD" ? null : JSON.stringify({ ok: true }),
        {
          headers: { "Content-Type": "application/json", "Cache-Control": "no-store" },
        },
      );
    }
    if (url.pathname === "/health/storage") {
      if (request.method !== "GET") return createErrorResponse(405, "Nur GET");
      if (Date.now() - storageHealthCheckedAt >= storageHealthLifetimeMilliseconds) {
        try {
          await Promise.all([
            env.AUDIO.head(storageHealthPath),
            env.SHEET_MUSIC.head(storageHealthPath),
          ]);
        } catch {
          return createStorageErrorResponse();
        }
        storageHealthCheckedAt = Date.now();
      }
      return createJsonResponse({ ok: true });
    }
    if (url.pathname === "/sign") {
      if (request.method !== "POST") return createErrorResponse(405, "Nur POST");
      return signPaths(request, env);
    }
    if (url.pathname === "/delete") {
      if (request.method !== "POST") return createErrorResponse(405, "Nur POST");
      return deleteUnusedFiles(request, env);
    }
    if (url.pathname.startsWith("/list/")) {
      if (request.method !== "GET") return createErrorResponse(405, "Nur GET");
      return listFiles(request, env, url.pathname.slice("/list/".length));
    }
    if (request.method !== "GET" && request.method !== "HEAD" && request.method !== "PUT") {
      return createErrorResponse(405, "Nur GET, HEAD und PUT");
    }
    const separatorIndex = url.pathname.indexOf("/", 1);
    if (separatorIndex < 0) return createErrorResponse(404, "Nicht gefunden");
    const bucketName = url.pathname.slice(1, separatorIndex);
    let path: string;
    try {
      path = decodeURIComponent(url.pathname.slice(separatorIndex + 1));
    } catch {
      return createErrorResponse(400, "Ungültiger Pfad");
    }
    if (request.method === "PUT") return uploadFile(request, env, context, bucketName, path);
    return serveFile(request, env, bucketName, path);
  },
} satisfies ExportedHandler<Env>;

// Fehlerklassen
class KeySetUnavailable extends Error {
  constructor(readonly code: string) { // Ablehnungscode wie jwks_unreachable
    super(code);
  }
}

class DatabaseUnavailable extends Error {}

// Buckets und Supabase
function findBucket(env: Env, bucketName: string): R2Bucket | undefined {
  switch (bucketName) {
    case "audio":
      return env.AUDIO;
    case "sheet_music":
      return env.SHEET_MUSIC;
    default:
      return undefined;
  }
}

/** Gibt die Supabase-URL ohne Leerzeichen und abschließende Schrägstriche zurück */
function getSupabaseBaseUrl(env: Env): string {
  return env.SUPABASE_URL.trim().replace(/\/+$/, "");
}

// Login
async function findLoginRejection(request: Request, env: Env): Promise<string | null> {
  const token = readBearerToken(request);
  if (token === null) return "missing_token";
  try {
    return isApprovedPayload(await verifyToken(token, env)) ? null : notApprovedRejection;
  } catch (error) {
    if (error instanceof KeySetUnavailable) return keySetUnavailableRejection;
    const code =
      typeof error === "object" && error !== null && "code" in error
        ? String(error.code)
        : error instanceof Error
          ? error.name
          : "unknown";
    const claim =
      typeof error === "object" && error !== null && "claim" in error
        ? `:${String(error.claim)}`
        : "";
    return `${code}${claim}`;
  }
}

function readBearerToken(request: Request): string | null {
  const authorizationHeader = request.headers.get("Authorization") ?? "";
  const match = /^Bearer\s+(.+)$/i.exec(authorizationHeader);
  return match === null ? null : match[1];
}

async function verifyToken(token: string, env: Env): Promise<JWTPayload> {
  const options = {
    issuer: `${getSupabaseBaseUrl(env)}/auth/v1`,
    audience: "authenticated",
  };
  let payload: JWTPayload;
  try {
    ({ payload } = await jwtVerify(token, await getKeySet(env), options));
  } catch (error) {
    if (
      typeof error === "object" &&
      error !== null &&
      "code" in error &&
      error.code === "ERR_JWKS_NO_MATCHING_KEY"
    ) {
      ({ payload } = await jwtVerify(token, await getKeySet(env, true), options));
    } else {
      throw error;
    }
  }
  if (payload.role !== "authenticated" || payload.is_anonymous === true) {
    throw new Error("Kein angemeldeter Nutzer");
  }
  return payload;
}

async function getKeySet(
  env: Env,
  shouldReload = false,
): Promise<ReturnType<typeof createLocalJWKSet>> {
  const configuredKeySetUrl = `${getSupabaseBaseUrl(env)}/auth/v1/.well-known/jwks.json`;
  const cacheAgeMilliseconds = Date.now() - keySetLoadedAt;
  const isCached = keySet !== undefined && keySetUrl === configuredKeySetUrl;
  if (
    isCached &&
    cacheAgeMilliseconds <
      (shouldReload ? keySetReloadCooldownMilliseconds : keySetLifetimeMilliseconds)
  ) {
    return keySet!;
  }
  let loadedKeySet: ReturnType<typeof createLocalJWKSet>;
  try {
    const response = await fetch(configuredKeySetUrl, {
      headers: { "User-Agent": userAgent, Accept: "application/json" },
      signal: AbortSignal.timeout(fetchTimeoutMilliseconds),
    });
    if (response.status !== 200) {
      throw new KeySetUnavailable(`jwks_status_${response.status}`);
    }
    loadedKeySet = createLocalJWKSet((await response.json()) as JSONWebKeySet);
  } catch (error) {
    if (error instanceof KeySetUnavailable) throw error;
    throw new KeySetUnavailable("jwks_unreachable");
  }
  keySet = loadedKeySet;
  keySetUrl = configuredKeySetUrl;
  keySetLoadedAt = Date.now();
  return keySet;
}

function createLoginRejectionResponse(rejection: string): Response {
  if (rejection === keySetUnavailableRejection) {
    return createErrorResponse(502, "Supabase nicht erreichbar");
  }
  if (rejection === notApprovedRejection) return createErrorResponse(403, "Nicht freigeschaltet");
  return createLoginErrorResponse();
}

/** Baut die 401-Antwort für fehlende oder ungültige Logins */
function createLoginErrorResponse(): Response {
  return createErrorResponse(401, "Nicht angemeldet");
}

async function requireAdminToken(request: Request, env: Env): Promise<string | Response> {
  const token = readBearerToken(request);
  if (token === null) return createLoginErrorResponse();
  try {
    await verifyToken(token, env);
  } catch (error) {
    if (error instanceof KeySetUnavailable) {
      return createErrorResponse(502, "Supabase nicht erreichbar");
    }
    return createLoginErrorResponse();
  }
  try {
    if ((await callDatabase(env, token, "is_admin", {})) !== true) {
      return createErrorResponse(403, "Keine Berechtigung");
    }
  } catch {
    return createDatabaseErrorResponse();
  }
  return token;
}

// Datenbank
async function callDatabase(
  env: Env,
  token: string,
  functionName: string,
  parameters: Record<string, unknown>,
): Promise<unknown> {
  try {
    const response = await fetch(`${getSupabaseBaseUrl(env)}/rest/v1/rpc/${functionName}`, {
      method: "POST",
      headers: {
        apikey: env.SUPABASE_PUBLISHABLE_KEY,
        Authorization: `Bearer ${token}`,
        "Content-Type": "application/json",
        Accept: "application/json",
        "User-Agent": userAgent,
      },
      body: JSON.stringify(parameters),
      signal: AbortSignal.timeout(fetchTimeoutMilliseconds),
    });
    if (response.status !== 200) throw new DatabaseUnavailable();
    return await response.json();
  } catch {
    throw new DatabaseUnavailable();
  }
}

/** Baut die 502-Antwort für eine nicht erreichbare Datenbank */
function createDatabaseErrorResponse(): Response {
  return createErrorResponse(502, "Datenbank nicht erreichbar");
}

// Anfragen
function isPathAllowed(path: string): boolean {
  return (
    path.length > 0 &&
    !path.startsWith("/") &&
    !/\p{Cs}/u.test(path) &&
    !path.split("/").some((segment) => segment === "" || segment === "." || segment === "..")
  );
}

async function readLimitedBody(request: Request, maximumBytes: number): Promise<string | null> {
  if (Number(request.headers.get("Content-Length") ?? 0) > maximumBytes) return null;
  if (request.body === null) return "";
  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let totalBytes = 0;
  for (;;) {
    const { done: isDone, value: chunk } = await reader.read();
    if (isDone) break;
    totalBytes += chunk.byteLength;
    if (totalBytes > maximumBytes) {
      await reader.cancel();
      return null;
    }
    chunks.push(chunk);
  }
  const bytes = new Uint8Array(totalBytes);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return new TextDecoder().decode(bytes);
}

// Antworten
function createErrorResponse(status: number, message: string): Response {
  return new Response(JSON.stringify({ error: message }), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

function createJsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}

/** Baut die 502-Antwort für einen nicht erreichbaren Speicher */
function createStorageErrorResponse(): Response {
  return createErrorResponse(502, "Speicher nicht erreichbar");
}

// Signieren
async function signPaths(request: Request, env: Env): Promise<Response> {
  const rejection = await findLoginRejection(request, env);
  if (rejection !== null) return createLoginRejectionResponse(rejection);
  let bodyText: string | null;
  try {
    bodyText = await readLimitedBody(request, maximumJsonBodyBytes);
  } catch {
    return createErrorResponse(400, "Anfrage abgebrochen");
  }
  if (bodyText === null) return createErrorResponse(413, "Anfrage zu groß");
  let parsedBody: unknown;
  try {
    parsedBody = JSON.parse(bodyText);
  } catch {
    return createErrorResponse(400, "Ungültiges JSON");
  }
  const { bucket: bucketName, paths, expiresIn } = (parsedBody ?? {}) as {
    bucket?: unknown;
    paths?: unknown;
    expiresIn?: unknown;
  };
  if (typeof bucketName !== "string" || findBucket(env, bucketName) === undefined) {
    return createErrorResponse(400, "Unbekannter Bucket");
  }
  if (
    !Array.isArray(paths) ||
    paths.length === 0 ||
    paths.length > maximumPathsPerRequest ||
    !paths.every(
      (path) =>
        typeof path === "string" && path.length <= maximumPathLength && isPathAllowed(path),
    )
  ) {
    return createErrorResponse(400, "Ungültige Pfade");
  }
  const validitySeconds =
    typeof expiresIn === "number" && Number.isFinite(expiresIn) && expiresIn > 0
      ? Math.min(Math.floor(expiresIn), maximumSignatureValiditySeconds)
      : maximumSignatureValiditySeconds;
  const expiresAt = Math.floor(Date.now() / 1000) + validitySeconds;
  const origin = new URL(request.url).origin;
  const signedUrls = await Promise.all(
    (paths as string[]).map(async (path) => ({
      path,
      url:
        `${origin}/${bucketName}/${encodeURIComponent(path)}` +
        `?expires=${expiresAt}&signature=${await createSignature(env, bucketName, path, expiresAt)}`,
      expiresAt,
    })),
  );
  return new Response(JSON.stringify({ urls: signedUrls }), {
    headers: { "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}

async function createSignature(
  env: Env,
  bucketName: string,
  path: string,
  expiresAt: number,
): Promise<string> {
  const key = await getSigningKey(env);
  return encodeHex(
    await crypto.subtle.sign("HMAC", key, encodeSignedContent(bucketName, path, expiresAt)),
  );
}

function encodeHex(bytes: ArrayBuffer): string {
  return [...new Uint8Array(bytes)]
    .map((byte) => byte.toString(16).padStart(2, "0"))
    .join("");
}

async function getSigningKey(env: Env): Promise<CryptoKey> {
  if (signingKey === undefined || signingKeySecret !== env.SIGNING_SECRET) {
    signingKey = await crypto.subtle.importKey(
      "raw",
      new TextEncoder().encode(env.SIGNING_SECRET),
      { name: "HMAC", hash: "SHA-256" },
      false,
      ["sign", "verify"],
    );
    signingKeySecret = env.SIGNING_SECRET;
  }
  return signingKey;
}

/**
 * Kodiert Bucket, Pfad und Ablaufzeitpunkt als Inhalt der Signatur
 * Format nie ändern, sonst werden alle ausgegebenen Signaturen ungültig
 */
function encodeSignedContent(bucketName: string, path: string, expiresAt: number): Uint8Array {
  return new TextEncoder().encode(`${bucketName}/${path}\n${expiresAt}`);
}

// Löschen
async function deleteUnusedFiles(request: Request, env: Env): Promise<Response> {
  const token = await requireAdminToken(request, env);
  if (token instanceof Response) return token;
  let bodyText: string | null;
  try {
    bodyText = await readLimitedBody(request, maximumJsonBodyBytes);
  } catch {
    return createErrorResponse(400, "Anfrage abgebrochen");
  }
  if (bodyText === null) return createErrorResponse(413, "Anfrage zu groß");
  let parsedBody: unknown;
  try {
    parsedBody = JSON.parse(bodyText);
  } catch {
    return createErrorResponse(400, "Ungültiges JSON");
  }
  const { bucket: bucketName, names: paths } = (parsedBody ?? {}) as {
    bucket?: unknown;
    names?: unknown;
  };
  if (typeof bucketName !== "string") return createErrorResponse(400, "Unbekannter Bucket");
  const bucket = findBucket(env, bucketName);
  if (bucket === undefined) return createErrorResponse(400, "Unbekannter Bucket");
  if (
    !Array.isArray(paths) ||
    paths.length === 0 ||
    paths.length > maximumPathsPerRequest ||
    !paths.every(
      (path) =>
        typeof path === "string" && path.length <= maximumPathLength && isPathAllowed(path),
    )
  ) {
    return createErrorResponse(400, "Ungültige Namen");
  }
  let metadataEntries: (R2Object | null)[];
  try {
    metadataEntries = await Promise.all(
      [...new Set(paths as string[])].map((path) => bucket.head(path)),
    );
  } catch {
    return createStorageErrorResponse();
  }
  const files = metadataEntries
    .filter((metadata): metadata is R2Object => metadata !== null)
    .map((metadata) => ({
      bucket: bucketName,
      name: metadata.key,
      uploaded_at: metadata.uploaded.toISOString(),
    }));
  if (files.length === 0) return createJsonResponse({ deleted: [] });
  let rows: unknown;
  try {
    rows = await callDatabase(env, token, "unused_files", { files });
  } catch {
    return createDatabaseErrorResponse();
  }
  if (!Array.isArray(rows)) return createDatabaseErrorResponse();
  const requestedPaths = new Set(files.map((file) => file.name));
  const deletablePaths = (rows as { bucket?: unknown; name?: unknown }[])
    .filter((row) => row.bucket === bucketName && typeof row.name === "string")
    .map((row) => row.name as string)
    .filter((path) => requestedPaths.has(path));
  if (deletablePaths.length > 0) {
    try {
      await bucket.delete(deletablePaths);
    } catch {
      return createStorageErrorResponse();
    }
  }
  return createJsonResponse({ deleted: deletablePaths });
}

// Auflisten
async function listFiles(request: Request, env: Env, bucketName: string): Promise<Response> {
  const bucket = findBucket(env, bucketName);
  if (bucket === undefined) return createErrorResponse(404, "Nicht gefunden");
  const token = await requireAdminToken(request, env);
  if (token instanceof Response) return token;
  const files: { bucket: string; name: string; bytes: number; uploaded_at: string }[] = [];
  let cursor: string | undefined;
  try {
    do {
      const page = await bucket.list({ limit: listPageSize, cursor });
      for (const object of page.objects) {
        files.push({
          bucket: bucketName,
          name: object.key,
          bytes: object.size,
          uploaded_at: object.uploaded.toISOString(),
        });
      }
      cursor = page.truncated ? page.cursor : undefined;
    } while (cursor !== undefined);
  } catch {
    return createStorageErrorResponse();
  }
  return createJsonResponse({ files });
}

// Hochladen
async function uploadFile(
  request: Request,
  env: Env,
  context: ExecutionContext,
  bucketName: string,
  path: string,
): Promise<Response> {
  const bucket = findBucket(env, bucketName);
  if (bucket === undefined || !uploadTypes[bucketName].pattern.test(path)) {
    return createErrorResponse(400, "Ungültiger Dateiname");
  }
  const token = await requireAdminToken(request, env);
  if (token instanceof Response) return token;
  const contentLength = Number(request.headers.get("Content-Length"));
  if (!Number.isInteger(contentLength) || contentLength <= 0 || request.body === null) {
    return createErrorResponse(411, "Dateigröße fehlt");
  }
  const shouldScanBitrates = bucketName === "audio";
  if (shouldScanBitrates && contentLength > maximumAudioUploadBytes) {
    return createErrorResponse(413, "Datei zu groß");
  }
  const sha256 = request.headers.get(sha256Header) ?? "";
  if (!sha256Pattern.test(sha256)) {
    return createErrorResponse(400, "Prüfsumme fehlt");
  }
  const isAlreadyReferenced = await isFileReferenced(env, token, bucketName, path);
  if (isAlreadyReferenced instanceof Response) return isAlreadyReferenced;
  if (isAlreadyReferenced) return createErrorResponse(409, "Datei gehört schon zu einem Song");
  try {
    if ((await bucket.head(path)) !== null) {
      return createErrorResponse(409, "Datei existiert schon");
    }
  } catch {
    return createStorageErrorResponse();
  }
  let body: ReadableStream | Uint8Array = request.body;
  if (shouldScanBitrates) {
    const mp3Bytes = await readMp3Upload(request, contentLength);
    if (mp3Bytes instanceof Response) return mp3Bytes;
    body = mp3Bytes;
  }
  const upload = putAndVerify(env, token, bucket, bucketName, path, body, sha256);
  context.waitUntil(upload);
  return upload;
}

async function readMp3Upload(
  request: Request,
  contentLength: number,
): Promise<Uint8Array | Response> {
  let mp3Bytes: Uint8Array;
  try {
    mp3Bytes = new Uint8Array(await request.arrayBuffer());
  } catch {
    return createErrorResponse(400, "Anfrage abgebrochen");
  }
  if (mp3Bytes.byteLength !== contentLength) {
    return createErrorResponse(400, "Dateigröße stimmt nicht");
  }
  const bitrateScan = scanMp3Bitrates(mp3Bytes);
  if (bitrateScan === null) return createErrorResponse(422, "Ungültige MP3-Datei");
  if (bitrateScan.isVariableBitrate) return createErrorResponse(422, "MP3 mit variabler Bitrate");
  return mp3Bytes;
}

async function putAndVerify(
  env: Env,
  token: string,
  bucket: R2Bucket,
  bucketName: string,
  path: string,
  body: ReadableStream | Uint8Array,
  sha256: string,
): Promise<Response> {
  let object: R2Object | null;
  try {
    object = await bucket.put(path, body, {
      onlyIf: { etagDoesNotMatch: "*" },
      httpMetadata: { contentType: uploadTypes[bucketName].contentType },
      sha256,
    });
  } catch {
    return createStorageErrorResponse();
  }
  if (object === null) return createErrorResponse(409, "Datei existiert schon");
  return (
    (await deleteIfReferenced(env, token, bucket, bucketName, path)) ??
    createJsonResponse({ name: object.key, bytes: object.size }, 201)
  );
}

async function deleteIfReferenced(
  env: Env,
  token: string,
  bucket: R2Bucket,
  bucketName: string,
  path: string,
): Promise<Response | null> {
  const isReferenced = await isFileReferenced(env, token, bucketName, path);
  if (isReferenced === false) return null;
  try {
    await bucket.delete(path);
  } catch {
    try {
      await bucket.delete(path);
    } catch {
      return createStorageErrorResponse();
    }
  }
  if (isReferenced instanceof Response) return isReferenced;
  return createErrorResponse(409, "Datei gehört schon zu einem Song");
}

async function isFileReferenced(
  env: Env,
  token: string,
  bucketName: string,
  path: string,
): Promise<boolean | Response> {
  let isReferenced: unknown;
  try {
    isReferenced = await callDatabase(env, token, "file_is_referenced", {
      bucket_name: bucketName,
      file_name: path,
    });
  } catch {
    return createDatabaseErrorResponse();
  }
  if (typeof isReferenced !== "boolean") return createDatabaseErrorResponse();
  return isReferenced;
}

// Ausliefern
async function serveFile(
  request: Request,
  env: Env,
  bucketName: string,
  path: string,
): Promise<Response> {
  const bucket = findBucket(env, bucketName);
  if (bucket === undefined || !isPathAllowed(path)) {
    return createErrorResponse(404, "Nicht gefunden");
  }
  const url = new URL(request.url);
  const expiresAtText = url.searchParams.get("expires");
  const signatureText = url.searchParams.get("signature");
  if (expiresAtText !== null && signatureText !== null) {
    if (!(await isSignatureValid(env, bucketName, path, expiresAtText, signatureText))) {
      return createErrorResponse(401, "Nicht angemeldet");
    }
  } else {
    const rejection = await findLoginRejection(request, env);
    if (rejection !== null) return createLoginRejectionResponse(rejection);
  }

  if (request.method === "HEAD") {
    let objectMetadata: R2Object | null;
    try {
      objectMetadata = await bucket.head(path);
    } catch {
      return createStorageErrorResponse();
    }
    if (objectMetadata === null) return createErrorResponse(404, "Nicht gefunden");
    const headers = createObjectHeaders(objectMetadata);
    headers.set("Content-Length", String(objectMetadata.size));
    return new Response(null, { headers });
  }

  let object: R2ObjectBody | R2Object | null;
  try {
    object = await bucket.get(path, {
      range: request.headers,
      onlyIf: request.headers,
    });
  } catch {
    if (!request.headers.has("Range")) return createStorageErrorResponse();
    let objectMetadata: R2Object | null;
    try {
      objectMetadata = await bucket.head(path);
    } catch {
      return createStorageErrorResponse();
    }
    if (objectMetadata === null) return createErrorResponse(404, "Nicht gefunden");
    return new Response(null, {
      status: 416,
      headers: { "Content-Range": `bytes */${objectMetadata.size}` },
    });
  }
  if (object === null) return createErrorResponse(404, "Nicht gefunden");
  const headers = createObjectHeaders(object);
  if (!("body" in object)) {
    if (didStrongPreconditionFail(request, object)) {
      headers.set("Cache-Control", "no-store");
      return new Response(null, { status: 412, headers });
    }
    return new Response(null, { status: 304, headers });
  }
  const range = object.range;
  if (range !== undefined && request.headers.has("Range")) {
    const { start, end } = computeContentRange(range, object.size);
    headers.set("Content-Range", `bytes ${start}-${end}/${object.size}`);
    headers.set("Content-Length", String(end - start + 1));
    return new Response(object.body, { status: 206, headers });
  }
  headers.set("Content-Length", String(object.size));
  return new Response(object.body, { headers });
}

async function isSignatureValid(
  env: Env,
  bucketName: string,
  path: string,
  expiresAtText: string,
  signatureText: string,
): Promise<boolean> {
  const expiresAt = Number(expiresAtText);
  const nowSeconds = Date.now() / 1000;
  if (
    !Number.isInteger(expiresAt) ||
    expiresAt < nowSeconds ||
    expiresAt > nowSeconds + maximumSignatureValiditySeconds + signatureClockSkewSeconds
  ) {
    return false;
  }
  if (!signaturePattern.test(signatureText)) return false;
  const key = await getSigningKey(env);
  return crypto.subtle.verify(
    "HMAC",
    key,
    decodeHex(signatureText),
    encodeSignedContent(bucketName, path, expiresAt),
  );
}

function decodeHex(hex: string): Uint8Array {
  const bytes = new Uint8Array(hex.length / 2);
  for (let index = 0; index < bytes.length; index++) {
    bytes[index] = parseInt(hex.slice(index * 2, index * 2 + 2), 16);
  }
  return bytes;
}

function createObjectHeaders(object: R2Object): Headers {
  const headers = new Headers();
  object.writeHttpMetadata(headers);
  headers.set("ETag", object.httpEtag);
  headers.set("Accept-Ranges", "bytes");
  headers.set("Cache-Control", "private, max-age=3600");
  headers.set("X-Content-Type-Options", "nosniff");
  return headers;
}

function didStrongPreconditionFail(request: Request, object: R2Object): boolean {
  const ifMatch = request.headers.get("If-Match");
  if (ifMatch !== null) {
    return (
      ifMatch.trim() !== "*" &&
      !ifMatch.split(",").some((entityTag) => entityTag.trim() === object.httpEtag)
    );
  }
  const ifUnmodifiedSince = request.headers.get("If-Unmodified-Since");
  if (ifUnmodifiedSince === null) return false;
  const sinceMilliseconds = Date.parse(ifUnmodifiedSince);
  return (
    !Number.isNaN(sinceMilliseconds) &&
    Math.floor(object.uploaded.getTime() / 1000) * 1000 > sinceMilliseconds
  );
}

function computeContentRange(range: R2Range, size: number): { start: number; end: number } {
  if ("suffix" in range) {
    const start = Math.max(0, size - range.suffix);
    return { start, end: size - 1 };
  }
  const start = range.offset ?? 0;
  const length = range.length ?? size - start;
  return { start, end: Math.min(size, start + length) - 1 };
}
