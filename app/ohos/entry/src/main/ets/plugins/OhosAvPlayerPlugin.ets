import media from '@ohos.multimedia.media';
import { BusinessError } from '@ohos.base';
import {
  Any,
  EventChannel,
  EventSink,
  FlutterPlugin,
  FlutterPluginBinding,
  Log,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult,
  StreamHandler,
  SurfaceTextureEntry,
  TextureRegistry
} from '@ohos/flutter_ohos';

const TAG = 'OhosAvPlayerPlugin';
const METHOD_CHANNEL_NAME = 'dev.ovp/avplayer';
const EVENT_CHANNEL_NAME = 'dev.ovp/avplayer/events';

class AvPlayerHolder {
  readonly playerId: number;
  readonly textureId: number;
  readonly surfaceEntry: SurfaceTextureEntry;
  private readonly textureRegistry: TextureRegistry;
  private readonly emitFn: (payload: Map<string, Object>) => void;

  private avPlayer: media.AVPlayer | null = null;
  private currentState: string = 'idle';
  private playing: boolean = false;
  private buffering: boolean = false;
  private positionMs: number = 0;
  private bufferedAheadMs: number = 0;
  private durationMs: number = 0;
  private rate: number = 1.0;
  private volume: number = 0.7;
  private muted: boolean = false;
  private videoWidth: number = 0;
  private videoHeight: number = 0;
  private errorMsg: string = '';
  private desiredPlaying: boolean = true;
  private pendingSeekMs: number = 0;
  private lastTimeEmitMs: number = 0;
  private disposed: boolean = false;
  private openSeq: number = 0;

  constructor(
    playerId: number,
    textureId: number,
    surfaceEntry: SurfaceTextureEntry,
    textureRegistry: TextureRegistry,
    emitFn: (payload: Map<string, Object>) => void
  ) {
    this.playerId = playerId;
    this.textureId = textureId;
    this.surfaceEntry = surfaceEntry;
    this.textureRegistry = textureRegistry;
    this.emitFn = emitFn;
  }

  async open(url: string, startPositionMs: number): Promise<void> {
    if (this.disposed) {
      return;
    }
    const seq = ++this.openSeq;
    await this.releasePlayer();
    if (this.disposed || seq !== this.openSeq) {
      return;
    }

    this.playing = false;
    this.buffering = true;
    this.positionMs = startPositionMs > 0 ? startPositionMs : 0;
    this.bufferedAheadMs = 0;
    this.durationMs = 0;
    this.errorMsg = '';
    this.desiredPlaying = true;
    this.pendingSeekMs = startPositionMs > 0 ? startPositionMs : 0;
    this.lastTimeEmitMs = 0;
    this.emitSnapshot();

    const player = await media.createAVPlayer();
    if (this.disposed || seq !== this.openSeq) {
      try {
        await player.release();
      } catch (_err) {
        // ignore stale release failure
      }
      return;
    }

    this.avPlayer = player;
    this.currentState = 'idle';
    this.attachListeners(player, seq);
    player.url = url;
  }

  private attachListeners(player: media.AVPlayer, seq: number): void {
    player.on('stateChange', (state: string) => {
      if (this.disposed || seq !== this.openSeq) {
        return;
      }
      this.currentState = state;
      if (state === 'initialized') {
        player.surfaceId = this.surfaceEntry.getSurfaceId().toString();
        player.prepare().catch((err: BusinessError) => {
          this.handleError(`AVPlayer prepare failed: ${err.code} ${err.message}`);
        });
      } else if (state === 'prepared') {
        this.applyVolume(player);
        this.applyRate(player);
        if (this.pendingSeekMs > 0) {
          const seekTarget = this.pendingSeekMs;
          this.pendingSeekMs = 0;
          try {
            player.seek(seekTarget);
          } catch (_err) {
            // ignore unsupported seek before playback
          }
        }
        if (this.desiredPlaying) {
          player.play().catch((err: BusinessError) => {
            this.handleError(`AVPlayer play failed: ${err.code} ${err.message}`);
          });
        } else {
          this.buffering = false;
          this.emitSnapshot();
        }
      } else if (state === 'playing') {
        this.playing = true;
        this.buffering = false;
        this.errorMsg = '';
        this.emitSnapshot();
      } else if (state === 'paused') {
        this.playing = false;
        this.emitSnapshot();
      } else if (state === 'completed') {
        this.playing = false;
        this.buffering = false;
        if (this.durationMs > 0) {
          this.positionMs = this.durationMs;
        }
        this.emitSnapshot();
      } else if (state === 'stopped' || state === 'released') {
        this.playing = false;
        this.buffering = false;
        this.emitSnapshot();
      } else if (state === 'error') {
        this.playing = false;
        this.buffering = false;
        this.emitSnapshot();
      }
    });

    player.on('timeUpdate', (timeMs: number) => {
      if (this.disposed || seq !== this.openSeq) {
        return;
      }
      this.positionMs = timeMs >= 0 ? timeMs : 0;
      const now = Date.now();
      if (now - this.lastTimeEmitMs >= 250 || this.positionMs === 0) {
        this.lastTimeEmitMs = now;
        this.emitSnapshot();
      }
    });

    player.on('durationUpdate', (durMs: number) => {
      if (this.disposed || seq !== this.openSeq) {
        return;
      }
      this.durationMs = durMs >= 0 ? durMs : 0;
      this.emitSnapshot();
    });

    player.on('bufferingUpdate', (infoType: media.BufferingInfoType, value: number) => {
      if (this.disposed || seq !== this.openSeq) {
        return;
      }
      if (infoType === media.BufferingInfoType.BUFFERING_START) {
        this.buffering = true;
      } else if (infoType === media.BufferingInfoType.BUFFERING_END) {
        this.buffering = false;
      } else if (infoType === media.BufferingInfoType.CACHED_DURATION) {
        this.bufferedAheadMs = value > 0 ? value : 0;
      }
      this.emitSnapshot();
    });

    player.on('videoSizeChange', (width: number, height: number) => {
      if (this.disposed || seq !== this.openSeq) {
        return;
      }
      if (width > 0 && height > 0) {
        this.videoWidth = width;
        this.videoHeight = height;
        try {
          this.textureRegistry.notifyTextureResizing(this.textureId, width, height);
        } catch (err) {
          Log.w(TAG, `notifyTextureResizing failed: ${String(err)}`);
        }
        this.emitSnapshot();
      }
    });

    player.on('error', (err: BusinessError) => {
      if (this.disposed || seq !== this.openSeq) {
        return;
      }
      this.handleError(`AVPlayer error ${err.code}: ${err.message}`);
    });
  }

  private handleError(message: string): void {
    Log.e(TAG, message);
    this.errorMsg = message;
    this.playing = false;
    this.buffering = false;
    this.emitSnapshot();
  }

  async play(): Promise<void> {
    this.desiredPlaying = true;
    const player = this.avPlayer;
    if (player == null) {
      return;
    }
    if (
      this.currentState === 'prepared' ||
      this.currentState === 'paused' ||
      this.currentState === 'completed'
    ) {
      await player.play();
    }
  }

  async pause(): Promise<void> {
    this.desiredPlaying = false;
    const player = this.avPlayer;
    if (player == null) {
      return;
    }
    if (this.currentState === 'playing') {
      await player.pause();
    }
  }

  seek(positionMs: number): void {
    const target = positionMs > 0 ? positionMs : 0;
    this.positionMs = target;
    this.lastTimeEmitMs = Date.now();
    const player = this.avPlayer;
    if (player == null) {
      this.pendingSeekMs = target;
      return;
    }
    if (
      this.currentState === 'prepared' ||
      this.currentState === 'playing' ||
      this.currentState === 'paused' ||
      this.currentState === 'completed'
    ) {
      try {
        player.seek(target);
      } catch (err) {
        Log.w(TAG, `seek failed: ${String(err)}`);
      }
    } else {
      this.pendingSeekMs = target;
    }
    this.emitSnapshot();
  }

  setRate(rate: number): void {
    this.rate = rate > 0 ? rate : 1.0;
    const player = this.avPlayer;
    if (player != null) {
      this.applyRate(player);
    }
    this.emitSnapshot();
  }

  setVolume(volume: number): void {
    const clamped = Math.max(0.0, Math.min(1.0, volume));
    this.volume = clamped;
    if (clamped > 0) {
      this.muted = false;
    }
    const player = this.avPlayer;
    if (player != null) {
      this.applyVolume(player);
    }
    this.emitSnapshot();
  }

  setMuted(muted: boolean): void {
    this.muted = muted;
    const player = this.avPlayer;
    if (player != null) {
      this.applyVolume(player);
    }
    this.emitSnapshot();
  }

  async selectSubtitle(trackUrl: string | null): Promise<void> {
    if (trackUrl == null || trackUrl.trim().length === 0) {
      return;
    }
    const player = this.avPlayer;
    if (player == null) {
      return;
    }
    try {
      await player.addSubtitleFromUrl(trackUrl.trim());
    } catch (err) {
      Log.w(TAG, `addSubtitleFromUrl failed: ${String(err)}`);
    }
  }

  private applyVolume(player: media.AVPlayer): void {
    if (
      this.currentState === 'prepared' ||
      this.currentState === 'playing' ||
      this.currentState === 'paused' ||
      this.currentState === 'completed'
    ) {
      try {
        player.setVolume(this.muted ? 0.0 : this.volume);
      } catch (err) {
        Log.w(TAG, `setVolume failed: ${String(err)}`);
      }
    }
  }

  private applyRate(player: media.AVPlayer): void {
    if (
      this.currentState === 'prepared' ||
      this.currentState === 'playing' ||
      this.currentState === 'paused' ||
      this.currentState === 'completed'
    ) {
      try {
        player.setSpeed(mapRateToSpeed(this.rate));
      } catch (err) {
        Log.w(TAG, `setSpeed failed: ${String(err)}`);
      }
    }
  }

  private emitSnapshot(): void {
    if (this.disposed) {
      return;
    }
    const payload = new Map<string, Object>();
    payload.set('playerId', this.playerId);
    payload.set('playing', this.playing);
    payload.set('buffering', this.buffering);
    payload.set('positionMs', Math.round(this.positionMs));
    payload.set('bufferedAheadMs', Math.round(this.bufferedAheadMs));
    payload.set('durationMs', Math.round(this.durationMs));
    payload.set('rate', this.rate);
    payload.set('volume', this.volume);
    payload.set('muted', this.muted);
    payload.set('videoWidth', Math.round(this.videoWidth));
    payload.set('videoHeight', Math.round(this.videoHeight));
    if (this.errorMsg.length > 0) {
      payload.set('error', this.errorMsg);
    }
    this.emitFn(payload);
  }

  private async releasePlayer(): Promise<void> {
    const player = this.avPlayer;
    this.avPlayer = null;
    this.currentState = 'idle';
    if (player == null) {
      return;
    }
    try {
      player.off('stateChange');
      player.off('timeUpdate');
      player.off('durationUpdate');
      player.off('bufferingUpdate');
      player.off('videoSizeChange');
      player.off('error');
    } catch (_err) {
      // ignore listener removal failures
    }
    try {
      await player.release();
    } catch (err) {
      Log.w(TAG, `release AVPlayer failed: ${String(err)}`);
    }
  }

  async dispose(): Promise<void> {
    if (this.disposed) {
      return;
    }
    this.disposed = true;
    this.openSeq++;
    await this.releasePlayer();
    try {
      this.textureRegistry.unregisterTexture(this.textureId);
    } catch (err) {
      Log.w(TAG, `unregisterTexture failed: ${String(err)}`);
    }
  }
}

function mapRateToSpeed(rate: number): media.PlaybackSpeed {
  if (rate <= 0.375) {
    return media.PlaybackSpeed.SPEED_FORWARD_0_25_X;
  }
  if (rate <= 0.625) {
    return media.PlaybackSpeed.SPEED_FORWARD_0_50_X;
  }
  if (rate <= 0.875) {
    return media.PlaybackSpeed.SPEED_FORWARD_0_75_X;
  }
  if (rate <= 1.125) {
    return media.PlaybackSpeed.SPEED_FORWARD_1_00_X;
  }
  if (rate <= 1.375) {
    return media.PlaybackSpeed.SPEED_FORWARD_1_25_X;
  }
  if (rate <= 1.625) {
    return media.PlaybackSpeed.SPEED_FORWARD_1_50_X;
  }
  if (rate <= 1.875) {
    return media.PlaybackSpeed.SPEED_FORWARD_1_75_X;
  }
  if (rate <= 2.5) {
    return media.PlaybackSpeed.SPEED_FORWARD_2_00_X;
  }
  return media.PlaybackSpeed.SPEED_FORWARD_3_00_X;
}

export default class OhosAvPlayerPlugin implements FlutterPlugin, MethodCallHandler, StreamHandler {
  private methodChannel: MethodChannel | null = null;
  private eventChannel: EventChannel | null = null;
  private eventSink: EventSink | null = null;
  private textureRegistry: TextureRegistry | null = null;
  private players: Map<number, AvPlayerHolder> = new Map<number, AvPlayerHolder>();

  getUniqueClassName(): string {
    return TAG;
  }

  onAttachedToEngine(binding: FlutterPluginBinding): void {
    this.textureRegistry = binding.getTextureRegistry();
    this.methodChannel = new MethodChannel(binding.getBinaryMessenger(), METHOD_CHANNEL_NAME);
    this.methodChannel.setMethodCallHandler(this);
    this.eventChannel = new EventChannel(binding.getBinaryMessenger(), EVENT_CHANNEL_NAME);
    this.eventChannel.setStreamHandler(this);
  }

  onDetachedFromEngine(_binding: FlutterPluginBinding): void {
    const holders = Array.from(this.players.values());
    this.players.clear();
    for (let i = 0; i < holders.length; i++) {
      holders[i].dispose().catch(() => {});
    }
    if (this.methodChannel != null) {
      this.methodChannel.setMethodCallHandler(null);
      this.methodChannel = null;
    }
    this.eventChannel = null;
    this.eventSink = null;
    this.textureRegistry = null;
  }

  onListen(_args: Any, events: EventSink): void {
    this.eventSink = events;
  }

  onCancel(_args: Any): void {
    this.eventSink = null;
  }

  private emitEvent(payload: Map<string, Object>): void {
    if (this.eventSink != null) {
      this.eventSink.success(payload);
    }
  }

  private getPlayerId(call: MethodCall): number {
    const raw = call.argument('playerId') as Object | null | undefined;
    if (typeof raw === 'number' && Number.isFinite(raw)) {
      return Math.round(raw);
    }
    return 1;
  }

  onMethodCall(call: MethodCall, result: MethodResult): void {
    const playerId = this.getPlayerId(call);
    switch (call.method) {
      case 'open': {
        const urlArg = call.argument('url') as Object | null | undefined;
        const url = typeof urlArg === 'string' ? urlArg.trim() : '';
        const startArg = call.argument('startPositionMs') as Object | null | undefined;
        const startPositionMs = typeof startArg === 'number' && startArg > 0 ? startArg : 0;
        if (url.length === 0) {
          result.error('INVALID_URL', 'Media URL is empty', null);
          return;
        }
        const registry = this.textureRegistry;
        if (registry == null) {
          result.error('NO_TEXTURE_REGISTRY', 'Flutter TextureRegistry is unavailable', null);
          return;
        }
        let holder = this.players.get(playerId);
        if (holder == null) {
          const textureId = registry.getTextureId();
          const surfaceEntry = registry.registerTexture(textureId);
          holder = new AvPlayerHolder(
            playerId,
            textureId,
            surfaceEntry,
            registry,
            (payload: Map<string, Object>) => this.emitEvent(payload)
          );
          this.players.set(playerId, holder);
        }
        const targetHolder = holder;
        targetHolder.open(url, startPositionMs).then(() => {
          result.success(targetHolder.textureId);
        }).catch((err: Error) => {
          result.error('OPEN_FAILED', err.message ?? String(err), null);
        });
        break;
      }
      case 'play': {
        const holder = this.players.get(playerId);
        if (holder == null) {
          result.success(null);
          return;
        }
        holder.play().then(() => result.success(null)).catch((err: Error) => {
          result.error('PLAY_FAILED', err.message ?? String(err), null);
        });
        break;
      }
      case 'pause': {
        const holder = this.players.get(playerId);
        if (holder == null) {
          result.success(null);
          return;
        }
        holder.pause().then(() => result.success(null)).catch((err: Error) => {
          result.error('PAUSE_FAILED', err.message ?? String(err), null);
        });
        break;
      }
      case 'seek': {
        const holder = this.players.get(playerId);
        const posArg = call.argument('positionMs') as Object | null | undefined;
        const posMs = typeof posArg === 'number' ? posArg : 0;
        holder?.seek(posMs);
        result.success(null);
        break;
      }
      case 'setRate': {
        const holder = this.players.get(playerId);
        const rateArg = call.argument('rate') as Object | null | undefined;
        const rate = typeof rateArg === 'number' ? rateArg : 1.0;
        holder?.setRate(rate);
        result.success(null);
        break;
      }
      case 'setVolume': {
        const holder = this.players.get(playerId);
        const volArg = call.argument('volume') as Object | null | undefined;
        const vol = typeof volArg === 'number' ? volArg : 0.7;
        holder?.setVolume(vol);
        result.success(null);
        break;
      }
      case 'setMuted': {
        const holder = this.players.get(playerId);
        const mutedArg = call.argument('muted') as Object | null | undefined;
        holder?.setMuted(mutedArg === true);
        result.success(null);
        break;
      }
      case 'selectSubtitle': {
        const holder = this.players.get(playerId);
        const urlArg = call.argument('url') as Object | null | undefined;
        const trackUrl = typeof urlArg === 'string' ? urlArg : null;
        if (holder == null) {
          result.success(null);
          return;
        }
        holder.selectSubtitle(trackUrl).then(() => result.success(null)).catch(() => {
          result.success(null);
        });
        break;
      }
      case 'dispose': {
        const holder = this.players.get(playerId);
        this.players.delete(playerId);
        if (holder == null) {
          result.success(null);
          return;
        }
        holder.dispose().then(() => result.success(null)).catch(() => {
          result.success(null);
        });
        break;
      }
      default:
        result.notImplemented();
        break;
    }
  }
}
