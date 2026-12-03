import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { webSocket } from '@kit.NetworkKit';
import { AppSettings } from '../model/AppSettings';
import { Log } from '../util/Logger';

class AudioTranscriptionConfig {
}

class SlidingWindowConfig {
}

class ContextWindowCompressionConfig {
  slidingWindow: SlidingWindowConfig = new SlidingWindowConfig();
}

class SessionResumptionConfig {
  handle?: string;

  constructor(handle?: string) {
    this.handle = handle;
  }
}

interface TranslationConfig {
  targetLanguageCode: string;
  echoTargetLanguage: boolean;
}

interface GenerationConfig {
  responseModalities: string[];
  translationConfig: TranslationConfig;
}

interface SystemInstructionPart {
  text: string;
}

interface SystemInstructionConfig {
  parts: SystemInstructionPart[];
}

interface SetupConfig {
  model: string;
  generationConfig: GenerationConfig;
  inputAudioTranscription: AudioTranscriptionConfig;
  outputAudioTranscription: AudioTranscriptionConfig;
  contextWindowCompression: ContextWindowCompressionConfig;
  sessionResumption: SessionResumptionConfig;
  systemInstruction?: SystemInstructionConfig;
}

interface SetupPayload {
  setup: SetupConfig;
}

interface AudioBlob {
  data: string;
  mimeType: string;
}

interface RealtimeInput {
  audio: AudioBlob;
}

interface AudioPayload {
  realtimeInput: RealtimeInput;
}

interface AudioStreamEndInput {
  audioStreamEnd: boolean;
}

interface AudioStreamEndPayload {
  realtimeInput: AudioStreamEndInput;
}

interface TranscriptMessage {
  text?: string;
}

interface InlineDataMessage {
  data?: string;
  mimeType?: string;
}

interface PartMessage {
  inlineData?: InlineDataMessage;
  text?: string;
}

interface ModelTurnMessage {
  parts?: PartMessage[];
}

interface ServerContentMessage {
  inputTranscription?: TranscriptMessage;
  outputTranscription?: TranscriptMessage;
  modelTurn?: ModelTurnMessage;
  interrupted?: boolean;
}

interface ApiErrorMessage {
  message?: string;
}

interface GoAwayMessage {
  timeLeft?: string;
}

interface SessionResumptionUpdateMessage {
  resumable?: boolean;
  newHandle?: string;
  token?: string;
}

interface GeminiServerMessage {
  setupComplete?: Object;
  serverContent?: ServerContentMessage;
  error?: ApiErrorMessage;
  goAway?: GoAwayMessage;
  sessionResumptionUpdate?: SessionResumptionUpdateMessage;
}

export interface GeminiLiveCallbacks {
  onStatus: (status: string) => void;
  onInputTranscript: (text: string) => void;
  onOutputTranscript: (text: string) => void;
  onAudio: (data: Uint8Array) => void;
  onInterrupted: () => void;
  onDisconnected: (reason: string) => void;
}

const MAX_PENDING_AUDIO_FRAMES: number = 200;
const MAX_UNANSWERED_AUDIO_FRAMES: number = 150;
const MAX_SESSION_AGE_MS: number = 9 * 60 * 1000;
const QUIET_HANDOVER_MS: number = 700;
const HANDOVER_WINDOW_MS: number = 20 * 1000;
const CONNECT_TIMEOUT_MS: number = 15 * 1000;
const INITIAL_STALL_TIMEOUT_MS: number = 10 * 1000;
const MAX_STALL_TIMEOUT_MS: number = 5 * 60 * 1000;
const HEALTHY_SESSION_MS: number = 30 * 1000;
const PCM16_BYTES_PER_MS: number = 32;
const AUDIBLE_RMS: number = 200;

export class GeminiLiveClient {
  private socket: webSocket.WebSocket | undefined = undefined;
  private callbacks: GeminiLiveCallbacks | undefined = undefined;
  private settings: AppSettings | undefined = undefined;
  private base64: util.Base64Helper = new util.Base64Helper();
  private textDecoder: util.TextDecoder = util.TextDecoder.create('utf-8');
  private active: boolean = false;
  private open: boolean = false;
  private ready: boolean = false;
  private everReady: boolean = false;
  private audioOutputEnabled: boolean = false;
  private intentionalClose: boolean = false;
  private disconnectNotified: boolean = false;
  private attemptUsedHandle: boolean = false;
  private sessionHandle: string | undefined = undefined;
  private sessionReadyAtMs: number = 0;
  private handoverAtMs: number = Number.MAX_SAFE_INTEGER;
  private handoverDeadlineMs: number = Number.MAX_SAFE_INTEGER;
  private retryCount: number = 0;
  private stallTimeoutMs: number = INITIAL_STALL_TIMEOUT_MS;
  private unansweredAudioMs: number = 0;
  private pendingFrames: string[] = [];
  private unansweredFrames: string[] = [];
  private connectTimer: number = -1;
  private reconnectTimer: number = -1;
  private handoverTimer: number = -1;
  private readyResolve: (() => void) | undefined = undefined;
  private readyReject: ((reason: Error) => void) | undefined = undefined;

  setCallbacks(callbacks: GeminiLiveCallbacks): void {
    this.callbacks = callbacks;
  }

  setAudioOutputEnabled(enabled: boolean): void {
    this.audioOutputEnabled = enabled;
  }

  async connect(settings: AppSettings): Promise<void> {
    await this.stop();
    this.settings = settings;
    this.audioOutputEnabled = settings.playbackEnabled;
    this.active = true;
    this.intentionalClose = false;
    this.disconnectNotified = false;
    this.everReady = false;
    this.attemptUsedHandle = false;
    this.sessionHandle = undefined;
    this.sessionReadyAtMs = 0;
    this.handoverAtMs = Number.MAX_SAFE_INTEGER;
    this.handoverDeadlineMs = Number.MAX_SAFE_INTEGER;
    this.retryCount = 0;
    this.stallTimeoutMs = INITIAL_STALL_TIMEOUT_MS;
    this.unansweredAudioMs = 0;
    this.pendingFrames = [];
    this.unansweredFrames = [];
    this.open = false;
    this.ready = false;

    const readyPromise: Promise<void> = new Promise<void>((resolve, reject) => {
      this.readyResolve = resolve;
      this.readyReject = reject;
    });

    await this.openAttempt('正在连接 Gemini…');
    return readyPromise;
  }

  sendAudio(pcm16: Uint8Array): void {
    if (!this.active || pcm16.length === 0) {
      return;
    }

    const audioBlob: AudioBlob = {
      data: this.base64.encodeToStringSync(pcm16, util.Type.BASIC),
      mimeType: 'audio/pcm;rate=16000'
    };
    const realtimeInput: RealtimeInput = { audio: audioBlob };
    const payload: AudioPayload = { realtimeInput: realtimeInput };
    const payloadJson: string = JSON.stringify(payload);

    const currentSocket: webSocket.WebSocket | undefined = this.socket;
    if (!this.ready || currentSocket === undefined) {
      this.enqueuePendingFrame(payloadJson);
      return;
    }

    this.flushPendingFrames(currentSocket);
    this.sendFrameOnSocket(currentSocket, payloadJson);

    if (this.isAudible(pcm16)) {
      this.unansweredAudioMs += Math.floor(pcm16.length / PCM16_BYTES_PER_MS);
      if (this.unansweredAudioMs >= this.stallTimeoutMs) {
        const triggeredSec: number = Math.round(this.stallTimeoutMs / 1000);
        this.stallTimeoutMs = Math.min(this.stallTimeoutMs * 2, MAX_STALL_TIMEOUT_MS);
        this.unansweredAudioMs = 0;
        Log.warn(`Watchdog: no response to ${triggeredSec}s of audible input, reconnecting...`);
        this.scheduleReconnect(false, '服务长时间无响应，正在重连…', false);
      }
    }
  }

  async stop(): Promise<void> {
    this.active = false;
    this.intentionalClose = true;
    this.everReady = false;
    this.attemptUsedHandle = false;
    this.sessionHandle = undefined;
    this.sessionReadyAtMs = 0;
    this.handoverAtMs = Number.MAX_SAFE_INTEGER;
    this.handoverDeadlineMs = Number.MAX_SAFE_INTEGER;
    this.retryCount = 0;
    this.unansweredAudioMs = 0;
    this.pendingFrames = [];
    this.unansweredFrames = [];
    this.clearConnectTimer();
    this.clearReconnectTimer();
    this.clearHandoverTimer();

    if (!this.ready && this.readyReject !== undefined) {
      this.readyReject(new Error('连接已取消'));
    }
    this.readyResolve = undefined;
    this.readyReject = undefined;
    const wasOpen: boolean = this.open;
    this.ready = false;
    this.open = false;

    const current: webSocket.WebSocket | undefined = this.socket;
    this.socket = undefined;
    if (current === undefined) {
      return;
    }

    if (wasOpen) {
      try {
        Log.info('Sending audioStreamEnd...');
        const realtimeInput: AudioStreamEndInput = { audioStreamEnd: true };
        const endPayload: AudioStreamEndPayload = { realtimeInput: realtimeInput };
        await current.send(JSON.stringify(endPayload));
      } catch (error) {
        Log.info(`Audio stream end was not sent: ${JSON.stringify(error)}`);
      }
    }

    try {
      Log.info('Closing WebSocket connection...');
      await current.close({ code: 1000, reason: 'User stopped translation' });
    } catch (error) {
      Log.warn(`WebSocket close failed: ${JSON.stringify(error)}`);
    }
  }

  private async openAttempt(statusText: string): Promise<void> {
    if (!this.active || this.settings === undefined) {
      return;
    }

    this.clearConnectTimer();
    this.clearHandoverTimer();
    this.open = false;
    this.ready = false;
    this.sessionReadyAtMs = 0;
    this.handoverAtMs = Number.MAX_SAFE_INTEGER;
    this.handoverDeadlineMs = Number.MAX_SAFE_INTEGER;
    this.unansweredAudioMs = 0;
    this.attemptUsedHandle = this.sessionHandle !== undefined && this.sessionHandle.length > 0;

    const url: string = this.buildWebSocketUrl(this.settings.apiBase, this.settings.apiKey);
    const maskedUrl: string = this.maskUrl(url);
    Log.info(`Connecting to Gemini WebSocket: ${maskedUrl} | model=${this.settings.model} | resuming=${this.attemptUsedHandle}`);

    const socket: webSocket.WebSocket = webSocket.createWebSocket();
    this.socket = socket;
    this.bindEvents(socket);

    this.connectTimer = setTimeout(() => {
      if (!this.active || this.socket !== socket || this.ready) {
        return;
      }
      Log.error(`Gemini connection timeout (${CONNECT_TIMEOUT_MS}ms). socket.open=${this.open}, ready=${this.ready}`);
      const timeoutMsg: string = this.open
        ? '连接 Gemini 超时（已连接服务器，但等待模型响应超时，请检查 API Key / 代理 或 语言设置）'
        : '连接 Gemini 超时（无法连接到服务器，模拟器请检查网络连接、代理或配置 API Base URL）';
      this.handleAttemptFailure(timeoutMsg);
    }, CONNECT_TIMEOUT_MS);

    this.callbacks?.onStatus(statusText);
    try {
      Log.info('Calling socket.connect()...');
      await socket.connect(url);
      Log.info('socket.connect() returned, awaiting open event...');
    } catch (error) {
      if (!this.active || this.socket !== socket) {
        return;
      }
      Log.error(`socket.connect() exception: ${JSON.stringify(error)}`);
      this.handleAttemptFailure(`无法建立网络连接：${JSON.stringify(error)}`);
    }
  }

  private bindEvents(socket: webSocket.WebSocket): void {
    socket.on('open', (error: BusinessError, value: Object) => {
      if (!this.active || this.socket !== socket) {
        return;
      }
      if (error) {
        Log.error(`WebSocket on('open') error: code=${error.code}, message=${error.message}, raw=${JSON.stringify(error)}`);
        this.handleAttemptFailure(`WebSocket 打开失败（${error.code ?? ''}）：${error.message ?? JSON.stringify(error)}`);
        return;
      }
      this.open = true;
      Log.info(`WebSocket opened successfully! Value: ${JSON.stringify(value)}`);
      this.callbacks?.onStatus(this.everReady ? '正在重连翻译会话…' : '正在初始化翻译模型…');
      setTimeout(() => {
        if (this.active && this.open && this.socket === socket) {
          this.sendSetup();
        }
      }, 50);
    });

    socket.on('message', (error: BusinessError, value: string | ArrayBuffer) => {
      if (!this.active || this.socket !== socket) {
        return;
      }
      if (error) {
        Log.error(`WebSocket on('message') error: ${error.message ?? JSON.stringify(error)}`);
        this.callbacks?.onStatus(`接收数据失败：${error.message}`);
        return;
      }
      let rawText: string = '';
      if (typeof value === 'string') {
        rawText = value;
      } else if (value) {
        try {
          rawText = this.textDecoder.decodeToString(new Uint8Array(value as ArrayBuffer));
        } catch (e) {
          Log.error(`Failed to decode binary message: ${JSON.stringify(e)}`);
          return;
        }
      }
      if (rawText.length > 0) {
        this.handleMessage(rawText, socket);
      }
    });

    socket.on('close', (error: BusinessError, value: webSocket.CloseResult) => {
      if (this.socket !== socket) {
        return;
      }
      Log.warn(`WebSocket on('close'): code=${value?.code}, reason=${value?.reason}, error=${JSON.stringify(error)}`);
      this.open = false;
      this.clearConnectTimer();
      this.clearHandoverTimer();
      if (!this.intentionalClose && this.active) {
        const detail: string = error
          ? error.message
          : `${value?.code ?? ''} ${value?.reason ?? ''}`.trim();
        this.handleAttemptFailure(detail.length > 0 ? `连接已断开：${detail}` : '连接已断开');
      }
    });

    socket.on('error', (error: BusinessError) => {
      if (!this.active || this.socket !== socket) {
        return;
      }
      Log.error(`WebSocket on('error'): code=${error?.code}, message=${error?.message}, raw=${JSON.stringify(error)}`);
      if (!this.intentionalClose) {
        const detail: string = error?.message ?? (error?.code ? `错误码 ${error.code}` : JSON.stringify(error));
        this.handleAttemptFailure(`Gemini 连接错误：${detail}`);
      }
    });
  }

  private sendSetup(): void {
    const currentSettings: AppSettings | undefined = this.settings;
    const currentSocket: webSocket.WebSocket | undefined = this.socket;
    if (currentSettings === undefined || currentSocket === undefined || !this.open) {
      return;
    }

    const translationConfig: TranslationConfig = {
      targetLanguageCode: currentSettings.targetLanguage,
      echoTargetLanguage: currentSettings.echoTargetLanguage
    };
    const generationConfig: GenerationConfig = {
      responseModalities: ['AUDIO'],
      translationConfig: translationConfig
    };
    const setupConfig: SetupConfig = {
      model: currentSettings.model,
      generationConfig: generationConfig,
      inputAudioTranscription: new AudioTranscriptionConfig(),
      outputAudioTranscription: new AudioTranscriptionConfig(),
      contextWindowCompression: new ContextWindowCompressionConfig(),
      sessionResumption: new SessionResumptionConfig(this.sessionHandle)
    };
    if (currentSettings.systemPrompt.length > 0) {
      const part: SystemInstructionPart = { text: currentSettings.systemPrompt };
      const sysInst: SystemInstructionConfig = { parts: [part] };
      setupConfig.systemInstruction = sysInst;
    }
    const payload: SetupPayload = { setup: setupConfig };
    const payloadJson: string = JSON.stringify(payload);
    Log.info(`Sending setup message. model=${currentSettings.model}, echoTarget=${currentSettings.echoTargetLanguage}, hasSystemPrompt=${currentSettings.systemPrompt.length > 0}, resuming=${this.sessionHandle !== undefined}`);

    currentSocket.send(payloadJson, (error: BusinessError, value: boolean) => {
      if (!this.active || this.socket !== currentSocket) {
        return;
      }
      if (error) {
        Log.error(`Failed to send setup message: ${error.message ?? JSON.stringify(error)}`);
        this.handleAttemptFailure(`模型初始化失败：${error.message}`);
      } else {
        Log.info(`Setup message sent successfully (result=${value}), awaiting setupComplete...`);
      }
    });
  }

  private handleMessage(raw: string, socket: webSocket.WebSocket): void {
    if (!this.active || this.socket !== socket) {
      return;
    }

    try {
      const message: GeminiServerMessage = JSON.parse(raw) as GeminiServerMessage;
      if (message.error !== undefined) {
        const errDetail: string = message.error.message ?? JSON.stringify(message.error);
        Log.error(`Gemini returned error message: ${errDetail}`);
        this.handleAttemptFailure(`Gemini 返回错误：${errDetail}`);
        return;
      }

      const resumptionUpdate: SessionResumptionUpdateMessage | undefined = message.sessionResumptionUpdate;
      if (resumptionUpdate !== undefined) {
        const newHandle: string = resumptionUpdate.newHandle ?? resumptionUpdate.token ?? '';
        if (resumptionUpdate.resumable === true && newHandle.length > 0) {
          this.sessionHandle = newHandle;
          Log.info('Gemini session resumption handle updated.');
        }
      }

      if (message.goAway !== undefined) {
        const timeLeft: string = message.goAway.timeLeft ?? '';
        Log.warn(`Gemini GoAway received. timeLeft=${timeLeft}`);
        const nowMs: number = Date.now();
        this.handoverAtMs = nowMs;
        this.handoverDeadlineMs = Math.min(
          this.handoverDeadlineMs,
          nowMs + Math.max(this.parseGoAwayMs(timeLeft) - 500, 0)
        );
        const waitMs: number = Math.min(QUIET_HANDOVER_MS, Math.max(this.handoverDeadlineMs - nowMs, 1));
        this.scheduleHandoverIn(waitMs);
        return;
      }

      if (message.setupComplete !== undefined) {
        if (this.ready) {
          return;
        }
        Log.info('Gemini setupComplete received! Translation is ready.');
        const isInitialReady: boolean = !this.everReady;
        this.ready = true;
        this.everReady = true;
        this.retryCount = 0;
        this.clearConnectTimer();

        const nowMs: number = Date.now();
        this.sessionReadyAtMs = nowMs;
        this.handoverAtMs = nowMs + MAX_SESSION_AGE_MS;
        this.handoverDeadlineMs = this.handoverAtMs + HANDOVER_WINDOW_MS;
        this.scheduleHandoverIn(MAX_SESSION_AGE_MS);

        this.flushPendingFrames(socket);
        this.callbacks?.onStatus(isInitialReady ? '翻译已就绪' : '正在实时翻译');
        if (this.readyResolve !== undefined) {
          this.readyResolve();
        }
        this.readyResolve = undefined;
        this.readyReject = undefined;
        return;
      }

      if (this.ready) {
        this.unansweredFrames = [];
        this.unansweredAudioMs = 0;
        this.stallTimeoutMs = INITIAL_STALL_TIMEOUT_MS;

        const nowMs: number = Date.now();
        if (nowMs >= this.handoverAtMs - QUIET_HANDOVER_MS) {
          const waitMs: number = Math.min(QUIET_HANDOVER_MS, Math.max(this.handoverDeadlineMs - nowMs, 1));
          this.scheduleHandoverIn(waitMs);
        }
      }

      const content: ServerContentMessage | undefined = message.serverContent;
      if (content === undefined) {
        return;
      }
      if (content.interrupted === true) {
        Log.info('Gemini turn interrupted');
        this.callbacks?.onInterrupted();
      }

      const inputText: string = content.inputTranscription?.text ?? '';
      if (inputText.length > 0) {
        Log.info(`Input transcript: ${inputText}`);
        this.callbacks?.onInputTranscript(inputText);
      }

      const outputText: string = content.outputTranscription?.text ?? '';
      if (outputText.length > 0) {
        Log.info(`Output transcript: ${outputText}`);
        this.callbacks?.onOutputTranscript(outputText);
      }

      const parts: PartMessage[] = content.modelTurn?.parts ?? [];
      for (let index = 0; index < parts.length; index++) {
        const part: PartMessage = parts[index];
        const inlineData: InlineDataMessage | undefined = part.inlineData;
        if (this.audioOutputEnabled && inlineData?.data !== undefined && inlineData.data.length > 0) {
          this.callbacks?.onAudio(this.base64.decodeSync(inlineData.data, util.Type.BASIC));
        }
        // Output transcription is authoritative. Fall back to a text part only
        // when this server message contains no transcription field.
        const partText: string = part.text ?? '';
        if (outputText.length === 0 && partText.length > 0) {
          Log.info(`Output text part: ${partText}`);
          this.callbacks?.onOutputTranscript(partText);
        }
      }
    } catch (error) {
      Log.error(`Failed to parse Gemini message: ${JSON.stringify(error)}, raw=${raw.substring(0, 200)}`);
      this.callbacks?.onStatus(`解析 Gemini 数据失败：${JSON.stringify(error)}`);
    }
  }

  private buildWebSocketUrl(apiBase: string, apiKey: string): string {
    let base: string = apiBase.trim();
    if (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    if (base.startsWith('https://')) {
      base = `wss://${base.substring('https://'.length)}`;
    } else if (base.startsWith('http://')) {
      base = `ws://${base.substring('http://'.length)}`;
    } else if (!base.startsWith('wss://') && !base.startsWith('ws://')) {
      const local: boolean = base.startsWith('localhost') || base.startsWith('127.0.0.1') ||
        base.startsWith('192.168.') || base.startsWith('10.');
      base = `${local ? 'ws' : 'wss'}://${base}`;
    }

    const endpoint: string = '/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent';
    if (base.includes(endpoint)) {
      return `${base}${base.includes('?') ? '&' : '?'}key=${encodeURIComponent(apiKey)}`;
    }
    return `${base}${endpoint}?key=${encodeURIComponent(apiKey)}`;
  }

  private handleAttemptFailure(reason: string): void {
    if (!this.active || this.intentionalClose) {
      return;
    }
    if (!this.everReady) {
      this.failConnection(reason);
      return;
    }
    Log.warn(`Active Gemini session interrupted (${reason}), scheduling self-healing reconnect...`);
    this.scheduleReconnect(false, '连接中断，正在重连…', true);
  }

  private scheduleReconnect(plannedHandover: boolean, statusText: string, keepSessionHandle: boolean): void {
    if (!this.active || this.intentionalClose || this.settings === undefined) {
      return;
    }

    const wasReady: boolean = this.ready;
    const sessionAgeMs: number = this.sessionReadyAtMs > 0 ? Date.now() - this.sessionReadyAtMs : 0;

    this.ready = false;
    this.open = false;
    this.clearConnectTimer();
    this.clearHandoverTimer();
    this.clearReconnectTimer();

    const oldSocket: webSocket.WebSocket | undefined = this.socket;
    this.socket = undefined;
    if (oldSocket !== undefined) {
      oldSocket.close({
        code: 1000,
        reason: plannedHandover ? 'Planned session handover' : 'Reconnecting session'
      }).catch((error: Object) => {
        Log.warn(`Closing previous WebSocket failed: ${JSON.stringify(error)}`);
      });
    }

    this.requeueUnanswered();

    if (!keepSessionHandle) {
      this.sessionHandle = undefined;
    }

    let delayMs: number = 0;
    if (plannedHandover) {
      this.retryCount = 0;
      delayMs = 0;
    } else if (this.attemptUsedHandle && !wasReady) {
      Log.warn('Resumption handle rejected or expired before ready; falling back to a fresh session.');
      this.sessionHandle = undefined;
      this.retryCount = 0;
      delayMs = 0;
    } else if (wasReady && sessionAgeMs >= HEALTHY_SESSION_MS) {
      this.retryCount = 0;
      delayMs = 0;
    } else {
      this.retryCount += 1;
      const delaySec: number = Math.min(1 << Math.min(this.retryCount - 1, 3), 8);
      delayMs = delaySec * 1000;
    }

    const displayStatus: string = delayMs > 0
      ? `${statusText}（${Math.round(delayMs / 1000)}s 后重试）`
      : statusText;
    this.callbacks?.onStatus(displayStatus);
    Log.info(`Scheduled reconnect #${this.retryCount} in ${delayMs}ms (planned=${plannedHandover}, keepHandle=${this.sessionHandle !== undefined})`);

    if (delayMs === 0) {
      this.openAttempt(statusText).catch((error: Object) => {
        Log.error(`Immediate reconnect openAttempt failed: ${JSON.stringify(error)}`);
      });
    } else {
      this.reconnectTimer = setTimeout(() => {
        this.reconnectTimer = -1;
        this.openAttempt(statusText).catch((error: Object) => {
          Log.error(`Delayed reconnect openAttempt failed: ${JSON.stringify(error)}`);
        });
      }, delayMs);
    }
  }

  private scheduleHandoverIn(delayMs: number): void {
    this.clearHandoverTimer();
    const safeDelayMs: number = Math.max(1, delayMs);
    this.handoverTimer = setTimeout(() => {
      this.handoverTimer = -1;
      if (!this.active || !this.ready || this.intentionalClose) {
        return;
      }
      Log.info('Performing planned session handover to prevent 10-minute WebSocket disconnect.');
      this.scheduleReconnect(true, '正在平滑续接翻译会话…', true);
    }, safeDelayMs);
  }

  private parseGoAwayMs(timeLeft: string): number {
    if (timeLeft.length > 0) {
      const cleaned: string = timeLeft.endsWith('s') ? timeLeft.substring(0, timeLeft.length - 1) : timeLeft;
      const seconds: number = Number.parseFloat(cleaned);
      if (Number.isFinite(seconds) && seconds >= 0) {
        return Math.floor(Math.min(seconds, 120) * 1000);
      }
    }
    return 5000;
  }

  private enqueuePendingFrame(frame: string): void {
    if (this.pendingFrames.length >= MAX_PENDING_AUDIO_FRAMES) {
      this.pendingFrames.shift();
    }
    this.pendingFrames.push(frame);
  }

  private recordUnansweredFrame(frame: string): void {
    this.unansweredFrames.push(frame);
    if (this.unansweredFrames.length > MAX_UNANSWERED_AUDIO_FRAMES) {
      this.unansweredFrames.shift();
    }
  }

  private requeueUnanswered(): void {
    if (this.unansweredFrames.length === 0) {
      return;
    }
    const merged: string[] = [];
    for (let i = 0; i < this.unansweredFrames.length; i++) {
      merged.push(this.unansweredFrames[i]);
    }
    for (let i = 0; i < this.pendingFrames.length; i++) {
      merged.push(this.pendingFrames[i]);
    }
    while (merged.length > MAX_PENDING_AUDIO_FRAMES) {
      merged.shift();
    }
    Log.info(`Re-queued ${this.unansweredFrames.length} unanswered audio frames for replay.`);
    this.pendingFrames = merged;
    this.unansweredFrames = [];
  }

  private flushPendingFrames(socket: webSocket.WebSocket): void {
    if (this.pendingFrames.length === 0) {
      return;
    }
    const queued: string[] = this.pendingFrames;
    this.pendingFrames = [];
    for (let i = 0; i < queued.length; i++) {
      if (!this.active || !this.ready || this.socket !== socket) {
        const remaining: string[] = queued.slice(i);
        const restored: string[] = [];
        for (let r = 0; r < remaining.length; r++) {
          restored.push(remaining[r]);
        }
        for (let p = 0; p < this.pendingFrames.length; p++) {
          restored.push(this.pendingFrames[p]);
        }
        while (restored.length > MAX_PENDING_AUDIO_FRAMES) {
          restored.shift();
        }
        this.pendingFrames = restored;
        break;
      }
      this.sendFrameOnSocket(socket, queued[i]);
    }
  }

  private sendFrameOnSocket(socket: webSocket.WebSocket, payloadJson: string): void {
    this.recordUnansweredFrame(payloadJson);
    socket.send(payloadJson).catch((error: BusinessError) => {
      if (!this.active || this.socket !== socket || this.intentionalClose) {
        return;
      }
      const msg: string = error?.message ?? JSON.stringify(error);
      Log.error(`Failed to send audio chunk: ${msg}`);
      this.handleAttemptFailure(`发送音频失败：${msg}`);
    });
  }

  private isAudible(pcm16: Uint8Array): boolean {
    const samples: number = Math.floor(pcm16.length / 2);
    if (samples <= 0) {
      return false;
    }
    let sumSquares: number = 0;
    for (let i = 0; i < samples; i++) {
      const lo: number = pcm16[i * 2];
      const hi: number = pcm16[i * 2 + 1];
      let sample: number = lo | (hi << 8);
      if (sample >= 0x8000) {
        sample -= 0x10000;
      }
      sumSquares += sample * sample;
    }
    return sumSquares > samples * AUDIBLE_RMS * AUDIBLE_RMS;
  }

  private maskUrl(url: string): string {
    const keyIdx = url.indexOf('key=');
    if (keyIdx >= 0) {
      const keyVal = url.substring(keyIdx + 4);
      const masked = keyVal.length > 8 ? `${keyVal.substring(0, 4)}...${keyVal.substring(keyVal.length - 4)}` : '***';
      return `${url.substring(0, keyIdx)}key=${masked}`;
    }
    return url;
  }

  private failConnection(message: string): void {
    Log.error(`failConnection: ${message}`);
    this.active = false;
    this.ready = false;
    this.open = false;
    this.clearConnectTimer();
    this.clearReconnectTimer();
    this.clearHandoverTimer();
    this.callbacks?.onStatus(message);
    this.rejectReady(message);
    this.notifyDisconnected(message);
  }

  private rejectReady(message: string): void {
    this.clearConnectTimer();
    if (this.readyReject !== undefined) {
      this.readyReject(new Error(message));
    }
    this.readyResolve = undefined;
    this.readyReject = undefined;
  }

  private notifyDisconnected(message: string): void {
    if (this.disconnectNotified) {
      return;
    }
    this.disconnectNotified = true;
    this.callbacks?.onDisconnected(message);
  }

  private clearConnectTimer(): void {
    if (this.connectTimer >= 0) {
      clearTimeout(this.connectTimer);
      this.connectTimer = -1;
    }
  }

  private clearReconnectTimer(): void {
    if (this.reconnectTimer >= 0) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = -1;
    }
  }

  private clearHandoverTimer(): void {
    if (this.handoverTimer >= 0) {
      clearTimeout(this.handoverTimer);
      this.handoverTimer = -1;
    }
  }
}
