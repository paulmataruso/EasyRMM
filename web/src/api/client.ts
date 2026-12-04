// Minimal fetch wrapper for the EasyRMM API.
// - Same-origin cookies: the session cookie is HttpOnly and never touched by script.
// - CSRF: unsafe methods send the session's synchronizer token in X-CSRF-Token.
//   The token comes from the session view and is held in memory only.
// - Errors use the server envelope {"error":{"code","message","fields"}} and become ApiError.
// - Every response names the console build the server serves (lib/consoleBuild).

import { BUILD_HEADER, noteServerBuild } from "../lib/consoleBuild";

export const API_BASE = "/api/v1";

const UNSAFE_METHODS = new Set(["POST", "PUT", "PATCH", "DELETE"]);

export interface ErrorEnvelope {
  error?: { code?: string; message?: string; fields?: Record<string, string>; counts?: Record<string, number>; lines?: number[] };
}

export class ApiError extends Error {
  readonly status: number;
  readonly code: string;
  readonly fields: Record<string, string>;
  /** What a refused deletion would delete with it, by kind (ADR-0066): sent back to confirm. */
  readonly counts: Record<string, number> | null;
  /** The numbers of the lines a refused text is about (ADR-0066: lines that look like secrets), never their text. */
  readonly lines: number[];

  constructor(status: number, code: string, message: string, fields: Record<string, string> = {}, counts: Record<string, number> | null = null, lines: number[] = []) {
    super(message);
    this.name = "ApiError";
    this.status = status;
    this.code = code;
    this.fields = fields;
    this.counts = counts;
    this.lines = lines;
  }

  /** The message for one request field, if the server rejected it. */
  field(name: string): string | null {
    return this.fields[name] ?? null;
  }
}

function defaultMessage(status: number): string {
  if (status === 0) return "The server could not be reached. Check your connection.";
  if (status === 429) return "Too many requests. Wait a moment and try again.";
  if (status >= 500) return "The server encountered an error. Try again later.";
  return `Request failed (${status}).`;
}

function defaultCode(status: number): string {
  switch (status) {
    case 0:
      return "network_error";
    case 400:
      return "bad_request";
    case 401:
      return "unauthenticated";
    case 403:
      return "forbidden";
    case 404:
      return "not_found";
    case 409:
      return "conflict";
    case 429:
      return "rate_limited";
    default:
      return status >= 500 ? "server_error" : "error";
  }
}

/** Turns any thrown value into a user-facing message. Validation errors name the first field problem. */
export function errorMessage(error: unknown): string {
  if (error instanceof ApiError) {
    const fields = Object.values(error.fields);
    if (error.code === "validation_failed" && fields.length === 1 && fields[0]) return fields[0];
    return error.message;
  }
  if (error instanceof Error) return error.message;
  return "Something went wrong.";
}

/** The server's message for one form field, or null. */
export function fieldError(error: unknown, name: string): string | null {
  return error instanceof ApiError ? error.field(name) : null;
}

export type QueryValue = string | number | boolean | null | undefined;
/** A list repeats its key once per value (?updateId=a&updateId=b). */
export type QueryParams = Record<string, QueryValue | readonly string[]>;

/** Builds a query string, skipping null/undefined/empty values. */
export function buildQuery(params?: QueryParams): string {
  if (!params) return "";
  const search = new URLSearchParams();
  for (const [key, value] of Object.entries(params)) {
    if (Array.isArray(value)) {
      for (const v of value) search.append(key, v);
      continue;
    }
    if (value === undefined || value === null || value === "") continue;
    search.append(key, String(value));
  }
  const text = search.toString();
  return text ? `?${text}` : "";
}

export function apiUrl(path: string, params?: QueryParams): string {
  return `${API_BASE}${path}${buildQuery(params)}`;
}

let csrfToken: string | null = null;

/** Set from every session view the server returns (sign-in, MFA, session probe). */
export function setCsrfToken(token: string | null): void {
  csrfToken = token || null;
}

type AuthListener = (error: ApiError) => void;
let authListener: AuthListener | null = null;

/** Registered by the auth provider: told when the session ends or still needs its second factor. */
export function setAuthErrorListener(listener: AuthListener | null): void {
  authListener = listener;
}

type StepUpHandler = () => Promise<boolean>;
let stepUpHandler: StepUpHandler | null = null;

/**
 * Registered by the step-up dialog (ADR-0055): asked when a request is refused with `step_up_required`. It
 * resolves true once the person has confirmed a second factor, and the request is sent again, once; false when
 * they gave up, and the refusal reaches the caller.
 */
export function setStepUpHandler(handler: StepUpHandler | null): void {
  stepUpHandler = handler;
}

export interface RequestOptions {
  /** The request is already the retry after a step-up: do not ask again. */
  noStepUp?: boolean;
  params?: QueryParams;
  body?: unknown;
  /** A file sent as the body as it is (application/octet-stream), instead of JSON. */
  file?: Blob;
  /** A multipart form sent as the body; the browser writes its Content-Type and boundary. */
  form?: FormData;
  /** Extra request headers (a file's name, for an upload). */
  headers?: Record<string, string>;
  signal?: AbortSignal;
  /** Do not notify the auth listener (sign-in screens and the session probe). */
  silentAuth?: boolean;
  /** The Accept header; JSON unless a file is asked for. */
  accept?: string;
}

async function send(method: string, path: string, options: RequestOptions): Promise<Response> {
  const headers: Record<string, string> = { Accept: options.accept ?? "application/json" };
  if (options.file !== undefined) headers["Content-Type"] = "application/octet-stream";
  else if (options.form === undefined && options.body !== undefined) headers["Content-Type"] = "application/json";
  if (UNSAFE_METHODS.has(method) && csrfToken) headers["X-CSRF-Token"] = csrfToken;
  Object.assign(headers, options.headers);
  const response = await fetch(apiUrl(path, options.params), {
    method,
    headers,
    body: options.form ?? options.file ?? (options.body !== undefined ? JSON.stringify(options.body) : undefined),
    credentials: "same-origin",
    cache: "no-store",
    signal: options.signal,
  });
  noteServerBuild(response.headers.get(BUILD_HEADER));
  return response;
}

async function readError(response: Response): Promise<ApiError> {
  let body: ErrorEnvelope = {};
  if ((response.headers.get("content-type") ?? "").includes("json")) {
    try {
      body = (await response.json()) as ErrorEnvelope;
    } catch {
      body = {};
    }
  }
  const e = body.error ?? {};
  return new ApiError(
    response.status,
    e.code || defaultCode(response.status),
    e.message || defaultMessage(response.status),
    e.fields ?? {},
    e.counts ?? null,
    e.lines ?? [],
  );
}

/** Refreshes the CSRF token from the current session; true when a token was obtained. */
async function refreshCsrf(): Promise<boolean> {
  try {
    const r = await send("GET", "/auth/session", {});
    if (!r.ok) return false;
    const view = (await r.json()) as { csrfToken?: string };
    setCsrfToken(view.csrfToken ?? null);
    return Boolean(view.csrfToken);
  } catch {
    return false;
  }
}

export async function request<T>(method: string, path: string, options: RequestOptions = {}): Promise<T> {
  let response: Response;
  try {
    response = await send(method, path, options);
  } catch (e) {
    if (e instanceof DOMException && e.name === "AbortError") throw e;
    throw new ApiError(0, "network_error", defaultMessage(0));
  }

  if (!response.ok) {
    let error = await readError(response);
    // The session rotated (sign-in elsewhere in this browser, MFA step): fetch the new token and retry once.
    if (error.code === "csrf_failed" && UNSAFE_METHODS.has(method) && (await refreshCsrf())) {
      try {
        response = await send(method, path, options);
      } catch {
        throw new ApiError(0, "network_error", defaultMessage(0));
      }
      if (response.ok) return parse<T>(response);
      error = await readError(response);
    }
    // The action needs a second factor confirmed in the last few minutes: ask for it, then send the request again.
    if (error.code === "step_up_required" && !options.noStepUp && stepUpHandler && (await stepUpHandler())) {
      return request<T>(method, path, { ...options, noStepUp: true });
    }
    const sessionProblem =
      (error.status === 401 && error.code === "unauthenticated") || (error.status === 403 && error.code === "mfa_required");
    if (sessionProblem && !options.silentAuth) authListener?.(error);
    throw error;
  }
  return parse<T>(response);
}

/** A file the server sent as a download. */
export interface Downloaded {
  blob: Blob;
  filename: string;
}

/**
 * Fetches a file the server serves as a download, and asks for a second factor first where the download needs one
 * (ADR-0055): the request is sent again once the person has confirmed it. A browser link cannot do that, which is why
 * these downloads go through here and are saved from memory (at most 64 MiB).
 */
export async function download(path: string, params?: QueryParams, signal?: AbortSignal): Promise<Downloaded> {
  const attempt = async (stepped: boolean): Promise<Downloaded> => {
    let response: Response;
    try {
      response = await send("GET", path, { params, signal, accept: "*/*" });
    } catch (e) {
      if (e instanceof DOMException && e.name === "AbortError") throw e;
      throw new ApiError(0, "network_error", defaultMessage(0));
    }
    if (!response.ok) {
      const error = await readError(response);
      if (error.code === "step_up_required" && !stepped && stepUpHandler && (await stepUpHandler())) return attempt(true);
      throw error;
    }
    const disposition = response.headers.get("content-disposition") ?? "";
    const name = /filename="([^"]+)"/.exec(disposition)?.[1] ?? "download";
    return { blob: await response.blob(), filename: name };
  };
  return attempt(false);
}

/** Saves a downloaded file under its name, as a browser does a link. */
export function saveDownload(file: Downloaded): void {
  const url = URL.createObjectURL(file.blob);
  const a = document.createElement("a");
  a.href = url;
  a.download = file.filename;
  document.body.appendChild(a);
  a.click();
  a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 10_000);
}

async function parse<T>(response: Response): Promise<T> {
  if (response.status === 204) return undefined as T;
  if ((response.headers.get("content-type") ?? "").includes("json")) return (await response.json()) as T;
  return (await response.text()) as T;
}

export const api = {
  get: <T>(path: string, params?: QueryParams, signal?: AbortSignal) => request<T>("GET", path, { params, signal }),
  post: <T = void>(path: string, body?: unknown) => request<T>("POST", path, { body: body ?? {} }),
  put: <T = void>(path: string, body?: unknown) => request<T>("PUT", path, { body: body ?? {} }),
  patch: <T = void>(path: string, body?: unknown) => request<T>("PATCH", path, { body: body ?? {} }),
  del: <T = void>(path: string, params?: QueryParams) => request<T>("DELETE", path, { params }),
  /** POSTs a file as the request body. */
  upload: <T = void>(path: string, file: Blob, extra?: { params?: QueryParams; headers?: Record<string, string> }) =>
    request<T>("POST", path, { file, ...extra }),
  /** POSTs a multipart form (a file with its fields). */
  postForm: <T = void>(path: string, form: FormData) => request<T>("POST", path, { form }),
};
