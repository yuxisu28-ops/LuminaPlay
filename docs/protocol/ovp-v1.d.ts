/**
 * Open Video Plugin Protocol (OVP) v1 — Public TypeScript Contract
 * License: MIT
 */

export type JsonValue =
  | null
  | boolean
  | number
  | string
  | JsonValue[]
  | { [key: string]: JsonValue | undefined };

export type WireValue =
  | null
  | boolean
  | number
  | string
  | Uint8Array
  | WireValue[]
  | { [key: string]: WireValue | undefined };

export type ErrorCode =
  | "AUTH_REQUIRED"
  | "AUTH_INVALID"
  | "AUTH_EXPIRED"
  | "NOT_FOUND"
  | "CONTENT_LOCKED"
  | "RATE_LIMITED"
  | "UPSTREAM_ERROR"
  | "UPSTREAM_CHANGED"
  | "INTERACTION_REQUIRED"
  | "NETWORK"
  | "TIMEOUT"
  | "CANCELLED"
  | "INVALID_ARGUMENT"
  | "UNSUPPORTED"
  | "INTERNAL"
  | "STORAGE_FULL";

export interface OvpFailure {
  code: ErrorCode;
  message: string;
  retryAfterSec?: number;
  retryable?: boolean;
  details?: JsonValue;
}

export interface CallContext {
  readonly requestId: string;
  readonly deadlineMs: number | null;
  readonly signal: AbortSignal;
}

export interface SelectOption {
  value: string;
  label: string;
}

export interface SettingSchema {
  key: string;
  type: "text" | "password" | "switch" | "number" | "select";
  label: string;
  description?: string;
  default?: string | boolean | number;
  placeholder?: string;
  min?: number;
  max?: number;
  options?: SelectOption[];
}

export interface PluginMeta {
  id: string;
  name: string;
  version: string;
  apiVersion: 1;
  kind?: "source" | "resolver";
  description?: string;
  author?: string;
  homepage?: string;
  updateUrl?: string;
  matches?: string[];
  linkDomains?: string[];
  defaultHeaders?: Record<string, string>;
  timeouts?: Partial<Record<"read" | "playback" | "login" | "transform", number>>;
  features?: string[];
  requires?: { type: "feature" | "api"; name: string }[];
  allowInsecureHttp?: boolean;
  mature?: boolean;
  settings?: SettingSchema[];
}

export type Codec = "h264" | "hevc" | "av1";
export type MediaFormat = "hls" | "dash" | "progressive";
export type MediaType = "movie" | "series" | "anime" | "variety" | "documentary" | "short" | "live" | "other";
export type PlaybackReason = "play" | "preload" | "refresh";
export type HostPlatform = "windows" | "macos" | "linux" | "android" | "ios" | "ohos";

export type ResourceTransform =
  | { type: "aes-cbc"; key: string; iv: string; padding?: "pkcs7" | "none" }
  | { type: "plugin"; name: string; state?: JsonValue };

export interface ResourceRef {
  url: string;
  headers?: Record<string, string>;
  transform?: ResourceTransform;
}

export type ImageRef = string | ResourceRef;

export interface Author {
  id: string;
  name: string;
  avatar?: ImageRef;
  description?: string;
  followers?: number;
}

export interface MediaItem {
  id: string;
  title: string;
  type?: MediaType;
  cover?: ImageRef;
  backdrop?: ImageRef;
  description?: string;
  tags?: string[];
  score?: number;
  year?: number;
  status?: "ongoing" | "finished" | "upcoming";
  episodeCount?: number;
  totalEpisodes?: number;
  durationSec?: number;
  stats?: Partial<Record<"plays" | "hot" | "likes" | "favorites" | "comments", number>>;
  author?: Author;
  publishedAt?: number;
  updatedAt?: number;
  badge?: string;
  entryEpisodeId?: string;
}

export interface Episode {
  id: string;
  index: number;
  season?: number;
  episodeNumber?: number;
  label?: string;
  title?: string;
  durationSec?: number;
  airDate?: number;
  thumbnail?: ImageRef;
  locked?: boolean;
  lockReason?: string;
}

export interface Playlist {
  id: string;
  label?: string;
  kind?: "main" | "dub" | "extra" | "other";
  episodes: Episode[];
  next?: string | null;
}

export interface MediaDetail extends MediaItem {
  playlists: Playlist[];
  seasons?: { number: number; label: string }[];
  people?: { name: string; role?: string; avatar?: ImageRef }[];
  trailers?: Stream[];
  interaction?: { liked?: boolean; favorited?: boolean; likedEpisodeIds?: string[] };
  related?: MediaItem[];
}

export interface PageParams {
  cursor?: string;
  limit?: number;
}

export interface Page<T> {
  items: T[];
  next?: string | null;
  total?: number;
}

interface StreamBase {
  url: string;
  codec?: Codec;
  label?: string;
  height?: number;
  bitrate?: number;
  serverId?: string;
  live?: boolean;
  headers?: Record<string, string>;
  transforms?: Partial<Record<"playlist" | "segment" | "key", ResourceTransform>>;
}

export type Stream = StreamBase & (
  | { kind?: "media"; format: MediaFormat }
  | { kind: "page"; resolverId?: string; format?: never }
  | { kind: "external"; external?: { app?: string; mime?: string }; format?: never }
);

export interface PlaybackServer {
  id: string;
  label?: string;
}

export interface SubtitleTrack {
  url: string;
  format: "vtt" | "srt" | "ass";
  language?: string;
  label?: string;
  default?: boolean;
  headers?: Record<string, string>;
}

export interface PlaybackInfo {
  streams: Stream[];
  servers?: PlaybackServer[];
  subtitles?: SubtitleTrack[];
  expiresAt?: number;
  durationSec?: number;
  resumeSec?: number;
  skip?: { introEndSec?: number; outroStartSec?: number };
}

export interface PlaybackParams {
  mediaId: string;
  episodeId: string;
  playlistId?: string;
  serverId?: string;
  reason: PlaybackReason;
  codecs: Codec[];
  maxHeight?: number;
}

export interface FilterOption {
  id: string;
  label: string;
}

export interface Filter {
  id: string;
  label: string;
  options: FilterOption[];
  multiple?: boolean;
}

export interface Category {
  id: string;
  label: string;
  children?: Category[];
  filters?: Filter[];
  sorts?: FilterOption[];
}

export interface Section {
  id: string;
  title?: string;
  layout: "banner" | "row" | "grid" | "list";
  imageAspect?: "portrait" | "landscape";
  items: MediaItem[];
  more?: boolean;
}

export interface Endpoint {
  id: string;
  label?: string;
  url: string;
}

export interface FormField {
  key: string;
  type: "text" | "password" | "email" | "number" | "otp" | "select" | "hidden" | "captcha";
  label?: string;
  placeholder?: string;
  required?: boolean;
  value?: string;
  options?: SelectOption[];
  image?: ImageRef;
}

export interface Form {
  title?: string;
  description?: string;
  fields: FormField[];
  submitLabel?: string;
}

export interface UserProfile {
  id: string;
  name: string;
  avatar?: ImageRef;
  description?: string;
  stats?: Record<string, number>;
}

export interface AuthMethod {
  id: string;
  label: string;
  form?: Form;
}

export type AuthResult =
  | { status: "ok"; user: UserProfile }
  | { status: "next"; form: Form };

export interface ArticleItem {
  id: string;
  title: string;
  summary?: string;
  cover?: ImageRef;
  tags?: string[];
  author?: Author;
  stats?: Partial<Record<"likes" | "comments" | "favorites" | "hot", number>>;
  publishedAt?: number;
  mediaId?: string;
}

export interface ArticleDetail extends ArticleItem {
  contentHtml?: string;
  contentText?: string;
  streams?: Stream[];
  interaction?: { liked?: boolean; favorited?: boolean };
}

export type CommentTarget =
  | { kind: "media"; mediaId: string; episodeId?: string }
  | { kind: "article"; articleId: string }
  | { kind: "replies"; commentId: string };

export interface Comment {
  id: string;
  author: { id?: string; name: string; avatar?: ImageRef };
  text: string;
  createdAt?: number;
  likes?: number;
  liked?: boolean;
  replyCount?: number;
  replies?: Comment[];
  pinned?: boolean;
  region?: string;
}

export interface Channel {
  id: string;
  name: string;
  logo?: ImageRef;
  number?: number;
  groupId?: string;
  now?: string;
}

export interface Programme {
  title: string;
  startAt: number;
  endAt: number;
  description?: string;
}

type Method<P, R> = (params: P, ctx: CallContext) => R | Promise<R>;

export interface OvpPlugin {
  media?: {
    getDetail: Method<{ id: string }, MediaDetail>;
    resolvePlayback: Method<PlaybackParams, PlaybackInfo>;
    listEpisodes?: Method<PageParams & { mediaId: string; playlistId: string }, Page<Episode>>;
    matchUrl?: Method<{ url: string }, { mediaId: string; episodeId?: string } | null>;
  };
  resolver?: {
    resolve: Method<
      { url: string; headers?: Record<string, string>; serverId?: string; reason: PlaybackReason; codecs: Codec[]; maxHeight?: number },
      PlaybackInfo
    >;
  };
  search?: {
    search: Method<PageParams & { query: string; filters?: Record<string, string[]> }, Page<MediaItem>>;
    getFilters?: Method<Record<string, never>, Filter[]>;
    suggest?: Method<{ query: string }, string[]>;
    trending?: Method<Record<string, never>, string[]>;
  };
  home?: {
    getSections: Method<PageParams, Page<Section>>;
    listSection?: Method<PageParams & { sectionId: string }, Page<MediaItem>>;
  };
  feed?: {
    list: Method<PageParams, Page<MediaItem>>;
  };
  catalog?: {
    getCategories: Method<Record<string, never>, Category[]>;
    list: Method<PageParams & { categoryId: string; filters?: Record<string, string[]>; sort?: string }, Page<MediaItem>>;
    getFilters?: Method<{ categoryId: string }, { filters?: Filter[]; sorts?: FilterOption[] }>;
  };
  live?: {
    getGroups: Method<Record<string, never>, { id: string; label: string }[]>;
    listChannels: Method<PageParams & { groupId?: string }, Page<Channel>>;
    resolve: Method<{ channelId: string; serverId?: string; codecs: Codec[]; maxHeight?: number; reason: PlaybackReason }, PlaybackInfo>;
    getProgrammes?: Method<{ channelId: string; from: number; to: number }, Programme[]>;
  };
  articles?: {
    list: Method<PageParams, Page<ArticleItem>>;
    getDetail: Method<{ id: string }, ArticleDetail>;
  };
  comments?: {
    list: Method<PageParams & { target: CommentTarget }, Page<Comment>>;
    send?: Method<{ target: CommentTarget; text: string }, Comment | void>;
    like?: Method<{ commentId: string; on: boolean }, void>;
  };
  interact?: {
    like?: Method<{ target: Exclude<CommentTarget, { kind: "replies" }>; on: boolean }, void>;
    favorite?: Method<{ target: Exclude<CommentTarget, { kind: "replies" }>; on: boolean; folderId?: string }, void>;
    follow?: Method<{ authorId: string; on: boolean }, void>;
  };
  auth?: {
    getMethods: Method<Record<string, never>, { methods: AuthMethod[]; registerUrl?: string }>;
    submit: Method<{ methodId: string; values: Record<string, string> }, AuthResult>;
    getProfile: Method<Record<string, never>, UserProfile | null>;
    logout: Method<Record<string, never>, void>;
  };
  library?: {
    listMedia: Method<PageParams & { kind: "favorites" | "likes" | "history"; folderId?: string }, Page<MediaItem>>;
    listFolders?: Method<Record<string, never>, { id: string; label: string; count?: number }[]>;
    listFollowing?: Method<PageParams, Page<Author>>;
  };
  progress?: {
    report: Method<{ mediaId: string; episodeId: string; positionSec: number; durationSec?: number; event: "start" | "heartbeat" | "pause" | "end" }, void>;
  };
  updates?: {
    check: Method<{ items: { mediaId: string; episodeCount?: number; updatedAt?: number }[] }, { mediaId: string; episodeCount?: number; updatedAt?: number; latestLabel?: string }[]>;
  };
  endpoints?: {
    list: Method<{ refresh?: boolean }, Endpoint[]>;
  };
  ui?: {
    getActions: Method<Record<string, never>, { id: string; label: string; description?: string; form: Form }[]>;
    submit: Method<{ actionId: string; values: Record<string, string> }, { status: "ok"; message?: string } | { status: "next"; form: Form }>;
  };
  transformResource?: Method<
    { kind: "image" | "playlist" | "segment" | "key"; name: string; state?: JsonValue; url: string; contentType?: string; data: Uint8Array },
    { data: Uint8Array; contentType?: string }
  >;
  dispose?: () => void;
}

export interface HostEnv {
  protocol: string;
  app: { name: string; version: string };
  plugin: { id: string; version: string };
  platform: HostPlatform;
  locale: string;
  features: readonly string[];
  media: { codecs: readonly Codec[]; formats: readonly MediaFormat[] };
}

export type HashAlgorithm = "md5" | "sha1" | "sha256" | "sha512";

export interface HostApi {
  env: HostEnv;
  endpoint: { readonly current: Endpoint | null; url(path: string): string };
  settings: { get<T>(key: string): T | undefined; getAll(): Record<string, JsonValue> };
  http: {
    fetch<T = string>(request: {
      url: string;
      method?: "GET" | "HEAD" | "POST" | "PUT" | "PATCH" | "DELETE";
      headers?: Record<string, string>;
      query?: Record<string, string | number | boolean | undefined>;
      body?: string | Uint8Array | { json: JsonValue } | { form: Record<string, string> };
      responseType?: "text" | "json" | "bytes";
      charset?: string;
      timeoutMs?: number;
      redirect?: "follow" | "manual";
      maxBytes?: number;
      cache?: { ttlSec: number; staleIfErrorSec?: number };
      retry?: 0 | 1 | 2;
      credentials?: "include" | "omit";
      signal?: AbortSignal;
    }): Promise<{ status: number; ok: boolean; url: string; headers: Record<string, string>; setCookies: string[]; data: T; fromCache: boolean }>;
  };
  cookies: {
    get(params: { url: string }): Promise<Array<{ name: string; value: string; domain?: string; path?: string; hostOnly?: boolean; expiresAt?: number; secure?: boolean; httpOnly?: boolean }>>;
    set(params: { url: string; cookie: { name: string; value: string; domain?: string; path?: string; expiresAt?: number; secure?: boolean; httpOnly?: boolean } }): Promise<void>;
    clear(params?: { url?: string }): Promise<void>;
  };
  storage: {
    get<T extends WireValue>(key: string): Promise<T | undefined>;
    set(key: string, value: WireValue, options?: { ttlSec?: number }): Promise<void>;
    delete(key: string): Promise<void>;
    keys(prefix?: string): Promise<string[]>;
    clear(): Promise<void>;
  };
  crypto: {
    digest(algorithm: HashAlgorithm, data: string | Uint8Array): Uint8Array;
    hmac(algorithm: HashAlgorithm, key: string | Uint8Array, data: string | Uint8Array): Uint8Array;
    aesEncrypt(params: { mode: "cbc" | "ecb" | "ctr" | "gcm"; key: Uint8Array; iv?: Uint8Array; padding?: "pkcs7" | "none"; aad?: Uint8Array }, data: Uint8Array): Uint8Array;
    aesDecrypt(params: { mode: "cbc" | "ecb" | "ctr" | "gcm"; key: Uint8Array; iv?: Uint8Array; padding?: "pkcs7" | "none"; aad?: Uint8Array }, data: Uint8Array): Uint8Array;
    rsaEncrypt(params: { publicKey: string; padding: "pkcs1" | "oaep-sha1" | "oaep-sha256" }, data: Uint8Array): Uint8Array;
    randomBytes(length: number): Uint8Array;
    randomUUID(): string;
  };
  codec: {
    base64Encode(data: string | Uint8Array, options?: { urlSafe?: boolean; pad?: boolean }): string;
    base64Decode(text: string): Uint8Array;
    hexEncode(data: string | Uint8Array): string;
    hexDecode(text: string): Uint8Array;
    utf8Encode(text: string): Uint8Array;
    utf8Decode(data: Uint8Array): string;
    decodeText(data: Uint8Array, charset: string): string;
  };
  html: {
    parse(html: string): HtmlNode;
  };
  log: Record<"debug" | "info" | "warn" | "error", (...args: unknown[]) => void>;
  webview?: {
    open(params: { url: string; title?: string; doneWhen: { urlPrefix?: string; cookieNames?: string[] }; timeoutSec?: number }): Promise<{ finalUrl: string }>;
  };
  OvpError: new (code: ErrorCode, message?: string, options?: { retryAfterSec?: number; retryable?: boolean; details?: JsonValue }) => Error & OvpFailure;
}

export interface HtmlNode {
  readonly tag: string;
  select(selector: string): HtmlNode[];
  first(selector: string): HtmlNode | null;
  text(): string;
  ownText(): string;
  attr(name: string): string | null;
  attrs(): Record<string, string>;
  html(): string;
  outerHtml(): string;
  parent(): HtmlNode | null;
  children(): HtmlNode[];
}

export type PluginFactory = (host: HostApi) => OvpPlugin | Promise<OvpPlugin>;
