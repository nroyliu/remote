import React, { useCallback, useEffect, useRef, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { LogicalSize, getCurrentWindow } from "@tauri-apps/api/window";
import {
  IconClipboard,
  IconCollapse,
  IconExpand,
  IconGrip,
  IconMaximize,
  IconMouse,
  IconPower,
  IconUpload,
  IconVolumeOff,
  IconVolumeOn,
} from "./Icons";
import { Titlebar } from "./Titlebar";
import { SessionTarget } from "./types";

interface Props {
  target: SessionTarget;
  onClose: () => void;
  isStandaloneWindow?: boolean;
  wallMode?: "preview" | "control";
  wallQuality?: WallQuality;
  onWallHudDragStart?: (event: React.MouseEvent) => void;
  onWallQualityChange?: (quality: WallQuality) => void;
  onRemoteDimensions?: (width: number, height: number) => void;
}

type QualityPreset = "smooth" | "balanced" | "hd" | "ultra";
type DisplayMode = "fill" | "ratio";

const TITLEBAR_HEIGHT = 36;

const PRESETS: Record<QualityPreset, { fps: number; quality: number; max_width: number; bitrate_kbps: number; label: string }> = {
  smooth: { fps: 24, quality: 86, max_width: 1920, bitrate_kbps: 2400, label: "流畅" },
  balanced: { fps: 30, quality: 90, max_width: 3840, bitrate_kbps: 5000, label: "平衡" },
  hd: { fps: 30, quality: 92, max_width: 3840, bitrate_kbps: 32000, label: "高清" },
  ultra: { fps: 30, quality: 94, max_width: 3840, bitrate_kbps: 50000, label: "4K 高清" },
};

export const WALL_PRESETS = {
  preview: { fps: 30, quality: 90, max_width: 1920, bitrate_kbps: 5000, label: "预览" },
  ...PRESETS,
};
export type WallQuality = "auto" | keyof typeof WALL_PRESETS;

function mapMouseButton(button: number): "left" | "right" | "middle" | null {
  if (button === 0) return "left";
  if (button === 1) return "middle";
  if (button === 2) return "right";
  return null;
}

function formatBandwidth(bytesPerSec: number): string {
  if (bytesPerSec >= 1024 * 1024) {
    return `${(bytesPerSec / (1024 * 1024)).toFixed(2)} MB/s`;
  }
  if (bytesPerSec >= 1024) {
    return `${Math.round(bytesPerSec / 1024)} KB/s`;
  }
  return `${bytesPerSec} B/s`;
}

/**
 * Splits an Annex-B H.264 bitstream into raw NAL units (without start codes).
 */
function splitAnnexBNals(data: Uint8Array): Uint8Array[] {
  const starts: { pos: number; len: number }[] = [];
  for (let i = 0; i + 3 < data.length; i++) {
    if (data[i] === 0 && data[i + 1] === 0) {
      if (data[i + 2] === 1) {
        starts.push({ pos: i, len: 3 });
        i += 2;
      } else if (i + 3 < data.length && data[i + 2] === 0 && data[i + 3] === 1) {
        starts.push({ pos: i, len: 4 });
        i += 3;
      }
    }
  }
  const nals: Uint8Array[] = [];
  for (let i = 0; i < starts.length; i++) {
    const start = starts[i].pos + starts[i].len;
    const end = i + 1 < starts.length ? starts[i + 1].pos : data.length;
    if (end > start) {
      nals.push(data.subarray(start, end));
    }
  }
  return nals;
}

/**
 * Builds an ISO/IEC 14496-15 AVCDecoderConfigurationRecord (avcC) from SPS & PPS NALs
 * plus the RFC 6381 codec string (e.g. "avc1.42c02a").
 */
function buildAvcC(sps: Uint8Array, pps: Uint8Array): { codec: string; description: Uint8Array } {
  const p = sps[1].toString(16).padStart(2, "0");
  const c = sps[2].toString(16).padStart(2, "0");
  const l = sps[3].toString(16).padStart(2, "0");
  const codec = `avc1.${p}${c}${l}`;

  const desc = new Uint8Array(11 + sps.length + pps.length);
  let off = 0;
  desc[off++] = 1; // configurationVersion
  desc[off++] = sps[1]; // AVCProfileIndication
  desc[off++] = sps[2]; // profile_compatibility
  desc[off++] = sps[3]; // AVCLevelIndication
  desc[off++] = 0xff; // lengthSizeMinusOne = 3 (4-byte NAL length)
  desc[off++] = 0xe1; // numOfSequenceParameterSets = 1
  desc[off++] = (sps.length >> 8) & 0xff;
  desc[off++] = sps.length & 0xff;
  desc.set(sps, off);
  off += sps.length;
  desc[off++] = 1; // numOfPictureParameterSets = 1
  desc[off++] = (pps.length >> 8) & 0xff;
  desc[off++] = pps.length & 0xff;
  desc.set(pps, off);
  return { codec, description: desc };
}

/**
 * Converts video slice NAL units into AVCC (4-byte big-endian length prefixed) format
 * for maximum compatibility with WebView2 / Chromium WebCodecs VideoDecoder.
 */
function nalsToAvcc(nals: Uint8Array[]): Uint8Array {
  let total = 0;
  for (const n of nals) total += 4 + n.length;
  const out = new Uint8Array(total);
  const view = new DataView(out.buffer);
  let off = 0;
  for (const n of nals) {
    view.setUint32(off, n.length, false);
    off += 4;
    out.set(n, off);
    off += n.length;
  }
  return out;
}

/**
 * Hardware-accelerated WebGL textured-quad renderer with 2D canvas fallback.
 * WebGL uploads VideoFrame / ImageBitmap synchronously via texImage2D and avoids
 * macOS WKWebView's deferred 2D CanvasRenderingContext2D IOSurface blank-frame bug.
 */
class CanvasVideoRenderer {
  private canvas: HTMLCanvasElement;
  private gl: WebGL2RenderingContext | WebGLRenderingContext | null = null;
  private tex: WebGLTexture | null = null;
  private ctx2d: CanvasRenderingContext2D | null = null;
  private checkedGlErrors = 0;

  constructor(canvas: HTMLCanvasElement) {
    this.canvas = canvas;
    if (!this.initWebGL()) {
      this.ctx2d = canvas.getContext("2d");
    }
  }

  private initWebGL(): boolean {
    const attrs: WebGLContextAttributes = {
      alpha: false,
      antialias: false,
      depth: false,
      stencil: false,
      preserveDrawingBuffer: true,
      powerPreference: "high-performance",
    };
    const gl =
      (this.canvas.getContext("webgl2", attrs) as WebGL2RenderingContext | null) ||
      (this.canvas.getContext("webgl", attrs) as WebGLRenderingContext | null);
    if (!gl) return false;

    const vsSrc = `
      attribute vec2 a_pos;
      varying vec2 v_uv;
      void main() {
        gl_Position = vec4(a_pos, 0.0, 1.0);
        v_uv = vec2((a_pos.x + 1.0) * 0.5, (1.0 - a_pos.y) * 0.5);
      }
    `;
    const fsSrc = `
      precision mediump float;
      uniform sampler2D u_tex;
      varying vec2 v_uv;
      void main() {
        gl_FragColor = vec4(texture2D(u_tex, v_uv).rgb, 1.0);
      }
    `;

    const compile = (type: number, src: string): WebGLShader | null => {
      const sh = gl.createShader(type);
      if (!sh) return null;
      gl.shaderSource(sh, src);
      gl.compileShader(sh);
      if (!gl.getShaderParameter(sh, gl.COMPILE_STATUS)) {
        gl.deleteShader(sh);
        return null;
      }
      return sh;
    };

    const vs = compile(gl.VERTEX_SHADER, vsSrc);
    const fs = compile(gl.FRAGMENT_SHADER, fsSrc);
    if (!vs || !fs) return false;

    const prog = gl.createProgram();
    if (!prog) return false;
    gl.attachShader(prog, vs);
    gl.attachShader(prog, fs);
    gl.linkProgram(prog);
    if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) {
      gl.deleteProgram(prog);
      return false;
    }
    gl.useProgram(prog);

    const buf = gl.createBuffer();
    gl.bindBuffer(gl.ARRAY_BUFFER, buf);
    gl.bufferData(
      gl.ARRAY_BUFFER,
      new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]),
      gl.STATIC_DRAW
    );
    const loc = gl.getAttribLocation(prog, "a_pos");
    gl.enableVertexAttribArray(loc);
    gl.vertexAttribPointer(loc, 2, gl.FLOAT, false, 0, 0);

    const tex = gl.createTexture();
    if (!tex) return false;
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, tex);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
    gl.uniform1i(gl.getUniformLocation(prog, "u_tex"), 0);

    this.gl = gl;
    this.tex = tex;
    return true;
  }

  draw(source: VideoFrame | ImageBitmap, width: number, height: number): boolean {
    if (width <= 0 || height <= 0) return false;
    if (this.canvas.width !== width || this.canvas.height !== height) {
      this.canvas.width = width;
      this.canvas.height = height;
    }

    if (this.gl && this.tex) {
      const gl = this.gl;
      try {
        gl.viewport(0, 0, width, height);
        gl.bindTexture(gl.TEXTURE_2D, this.tex);
        gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, source);
        gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
        gl.flush();
        if (this.checkedGlErrors < 5) {
          this.checkedGlErrors += 1;
          if (gl.getError() !== gl.NO_ERROR) {
            return false;
          }
        }
        return true;
      } catch {
        return false;
      }
    }

    if (this.ctx2d) {
      try {
        this.ctx2d.drawImage(source, 0, 0, width, height);
        return true;
      } catch {
        return false;
      }
    }
    return false;
  }
}

export const RemoteSessionView: React.FC<Props> = ({
  target,
  onClose,
  isStandaloneWindow = false,
  wallMode,
  wallQuality = "auto",
  onWallHudDragStart,
  onWallQualityChange,
  onRemoteDimensions,
}) => {
  const canvasRef = useRef<HTMLCanvasElement | null>(null);
  const wsRef = useRef<WebSocket | null>(null);
  const heldModifiers = useRef(new Map<string, React.ModifierKey>());
  const containerRef = useRef<HTMLDivElement | null>(null);
  const stageRef = useRef<HTMLDivElement | null>(null);
  const hudRef = useRef<HTMLDivElement | null>(null);
  const fileInputRef = useRef<HTMLInputElement | null>(null);
  const hudDragRef = useRef<{
    startX: number;
    startY: number;
    originX: number;
    originY: number;
    moved: boolean;
  } | null>(null);
  const lastMoveSentRef = useRef<number>(0);
  const remoteDimsRef = useRef<{ w: number; h: number }>({ w: 1920, h: 1080 });
  const adjustingSizeRef = useRef<boolean>(false);
  const clipboardSyncRef = useRef(!wallMode);
  const lastSyncedClipRef = useRef<string>("");
  const audioEnabledRef = useRef(!wallMode);
  const audioCtxRef = useRef<AudioContext | null>(null);
  const nextAudioTimeRef = useRef<number>(0);

  // Metrics refs
  const frameCountRef = useRef<number>(0);
  const bytesRecvRef = useRef<number>(0);

  // JPEG fallback rendering refs
  const renderingJpegRef = useRef<boolean>(false);
  const pendingJpegRef = useRef<ArrayBuffer | null>(null);

  // WebCodecs H.264 decoder refs
  const rendererRef = useRef<CanvasVideoRenderer | null>(null);
  const decoderRef = useRef<VideoDecoder | null>(null);
  const decoderKeyRef = useRef<string>("");
  const waitingKeyFrameRef = useRef<boolean>(true);
  const h264TimestampRef = useRef<number>(0);
  const h264PacketsRecvRef = useRef<number>(0);
  const h264FramesOutRef = useRef<number>(0);
  const preferH264Ref = useRef<boolean>(typeof VideoDecoder !== "undefined");
  const pendingVideoFrameRef = useRef<VideoFrame | null>(null);
  const activeVideoFrameRef = useRef<VideoFrame | null>(null);
  const rafIdRef = useRef<number | null>(null);
  const bitmapFallbackRef = useRef<boolean>(false);

  const [connState, setConnState] = useState<"connecting" | "connected" | "error">("connecting");
  const [statusText, setStatusText] = useState("正在建立连接...");
  const [remoteName, setRemoteName] = useState(target.label);
  const [fps, setFps] = useState(0);
  const [bandwidth, setBandwidth] = useState("0 KB/s");
  const [rtt, setRtt] = useState<number | null>(null);
  const [codecLabel, setCodecLabel] = useState<string>("H.264");
  const [hostStatsTip, setHostStatsTip] = useState<string>("");
  const [hasRenderedFrame, setHasRenderedFrame] = useState<boolean>(false);
  const [rxPackets, setRxPackets] = useState<number>(0);
  const [preset, setPreset] = useState<QualityPreset>("balanced");
  const presetRef = useRef<QualityPreset>("balanced");
  const wallPreset = wallQuality === "auto" ? (wallMode === "preview" ? "preview" : "balanced") : wallQuality;
  const wallPresetRef = useRef(wallPreset);
  const heldInputs = useRef(new Map<string, Record<string, unknown>>());
  const [displayMode, setDisplayMode] = useState<DisplayMode>(isStandaloneWindow ? "ratio" : "fill");
  const [clipboardSync, setClipboardSync] = useState<boolean>(true);
  const [audioEnabled, setAudioEnabled] = useState<boolean>(true);
  const [inputEnabled, setInputEnabled] = useState<boolean>(true);
  const [localOverride, setLocalOverride] = useState<boolean>(false);
  const [isFullscreen, setIsFullscreen] = useState<boolean>(false);
  const [hudPinned, setHudPinned] = useState(false);
  const [hudExpanded, setHudExpanded] = useState(false);
  const [hudPos, setHudPos] = useState<{ x: number; y: number } | null>(null);
  const [isDragOver, setIsDragOver] = useState(false);
  const [fileTransfer, setFileTransfer] = useState<{
    name: string;
    percent: number;
    status: string;
    done: boolean;
  } | null>(null);
  const authTimerRef = useRef<number | null>(null);

  const snapWindowToRemoteRatio = useCallback(async () => {
    if (!isStandaloneWindow && !wallMode) return;
    const { w, h } = remoteDimsRef.current;
    if (w <= 0 || h <= 0) return;
    if (wallMode) {
      setDisplayMode("ratio");
      return;
    }
    try {
      const win = getCurrentWindow();
      const [fs, max] = await Promise.all([win.isFullscreen(), win.isMaximized()]);
      if (fs || max) return;

      const aspect = w / h;
      const curW = Math.max(640, window.innerWidth);
      const maxH = Math.max(420, Math.floor((window.screen.availHeight || 900) * 0.88));
      const maxW = Math.max(640, Math.floor((window.screen.availWidth || 1600) * 0.92));

      let targetW = Math.min(curW, maxW);
      let targetStageH = Math.round(targetW / aspect);
      if (targetStageH + TITLEBAR_HEIGHT > maxH) {
        targetStageH = maxH - TITLEBAR_HEIGHT;
        targetW = Math.round(targetStageH * aspect);
      }
      const targetH = targetStageH + TITLEBAR_HEIGHT;

      if (Math.abs(window.innerWidth - targetW) <= 2 && Math.abs(window.innerHeight - targetH) <= 2) {
        return;
      }

      adjustingSizeRef.current = true;
      await win.setSize(new LogicalSize(targetW, targetH));
      window.setTimeout(() => {
        adjustingSizeRef.current = false;
      }, 220);
    } catch {
      adjustingSizeRef.current = false;
    }
  }, [isStandaloneWindow, wallMode]);

  useEffect(() => {
    if (displayMode !== "ratio") return;
    void snapWindowToRemoteRatio();

    let timer: number | null = null;
    const onResize = () => {
      if (adjustingSizeRef.current) return;
      if (timer !== null) window.clearTimeout(timer);
      timer = window.setTimeout(() => {
        void snapWindowToRemoteRatio();
      }, 180);
    };
    window.addEventListener("resize", onResize);
    return () => {
      window.removeEventListener("resize", onResize);
      if (timer !== null) window.clearTimeout(timer);
    };
  }, [displayMode, snapWindowToRemoteRatio]);

  useEffect(() => {
    let disposed = false;
    setConnState("connecting");
    setStatusText("正在建立连接...");

    const ws = new WebSocket(target.wsUrl);
    ws.binaryType = "arraybuffer";
    wsRef.current = ws;

    const getRenderer = (): CanvasVideoRenderer | null => {
      const canvas = canvasRef.current;
      if (!canvas) return null;
      if (!rendererRef.current) {
        rendererRef.current = new CanvasVideoRenderer(canvas);
      }
      return rendererRef.current;
    };

    const releaseVideoFrames = () => {
      if (rafIdRef.current !== null) {
        window.cancelAnimationFrame(rafIdRef.current);
        rafIdRef.current = null;
      }
      if (pendingVideoFrameRef.current) {
        try {
          pendingVideoFrameRef.current.close();
        } catch {
          // ignore
        }
        pendingVideoFrameRef.current = null;
      }
      if (activeVideoFrameRef.current) {
        try {
          activeVideoFrameRef.current.close();
        } catch {
          // ignore
        }
        activeVideoFrameRef.current = null;
      }
    };

    const closeDecoder = () => {
      releaseVideoFrames();
      if (decoderRef.current) {
        try {
          if (decoderRef.current.state !== "closed") {
            decoderRef.current.close();
          }
        } catch {
          // ignore
        }
        decoderRef.current = null;
      }
      decoderKeyRef.current = "";
      waitingKeyFrameRef.current = true;
    };

    const fallbackToJpeg = () => {
      closeDecoder();
      preferH264Ref.current = false;
      setCodecLabel("JPEG");
      if (ws.readyState === WebSocket.OPEN) {
        ws.send(
          JSON.stringify({
            type: "stream_config",
            ...(wallMode ? WALL_PRESETS[wallPresetRef.current] : PRESETS[presetRef.current]),
            prefer_h264: false,
          })
        );
      }
    };

    const renderPendingVideoFrame = () => {
      rafIdRef.current = null;
      const frame = pendingVideoFrameRef.current;
      pendingVideoFrameRef.current = null;
      if (!frame) return;

      const renderer = getRenderer();
      const fw = frame.displayWidth || frame.codedWidth || remoteDimsRef.current.w;
      const fh = frame.displayHeight || frame.codedHeight || remoteDimsRef.current.h;
      if (!renderer || fw <= 0 || fh <= 0) {
        frame.close();
        return;
      }

      const drawViaBitmap = (vf: VideoFrame) => {
        createImageBitmap(vf)
          .then((bmp) => {
            const ok = renderer.draw(bmp, bmp.width || fw, bmp.height || fh);
            bmp.close();
            vf.close();
            if (ok) {
              frameCountRef.current += 1;
              h264FramesOutRef.current += 1;
              setHasRenderedFrame(true);
            } else {
              fallbackToJpeg();
            }
          })
          .catch(() => {
            vf.close();
            fallbackToJpeg();
          });
      };

      if (bitmapFallbackRef.current) {
        drawViaBitmap(frame);
        return;
      }

      if (renderer.draw(frame, fw, fh)) {
        // Keep the just-drawn VideoFrame alive until the next frame replaces it so
        // macOS WKWebView never destroys its CVPixelBuffer/IOSurface before compositing.
        if (activeVideoFrameRef.current) {
          try {
            activeVideoFrameRef.current.close();
          } catch {
            // ignore
          }
        }
        activeVideoFrameRef.current = frame;
        frameCountRef.current += 1;
        h264FramesOutRef.current += 1;
        setHasRenderedFrame(true);
      } else {
        bitmapFallbackRef.current = true;
        drawViaBitmap(frame);
      }
    };

    const ensureH264Decoder = (
      codecStr: string,
      description: Uint8Array,
      width: number,
      height: number
    ): VideoDecoder | null => {
      if (typeof VideoDecoder === "undefined") {
        fallbackToJpeg();
        return null;
      }
      const configKey = `${codecStr}@${width}x${height}:${description.length}`;
      if (
        decoderRef.current &&
        decoderRef.current.state === "configured" &&
        decoderKeyRef.current === configKey
      ) {
        return decoderRef.current;
      }

      closeDecoder();
      try {
        const dec = new VideoDecoder({
          output: (videoFrame) => {
            if (disposed) {
              videoFrame.close();
              return;
            }
            if (pendingVideoFrameRef.current) {
              try {
                pendingVideoFrameRef.current.close();
              } catch {
                // ignore
              }
            }
            pendingVideoFrameRef.current = videoFrame;
            if (rafIdRef.current === null) {
              rafIdRef.current = window.requestAnimationFrame(renderPendingVideoFrame);
            }
          },
          error: () => {
            fallbackToJpeg();
          },
        });
        dec.configure({
          codec: codecStr,
          description,
          codedWidth: width,
          codedHeight: height,
          hardwareAcceleration: "no-preference",
          optimizeForLatency: true,
        });
        decoderRef.current = dec;
        decoderKeyRef.current = configKey;
        return dec;
      } catch {
        fallbackToJpeg();
        return null;
      }
    };

    const renderJpegBuffer = async (initial: ArrayBuffer) => {
      renderingJpegRef.current = true;
      let current: ArrayBuffer | null = initial;
      try {
        while (current) {
          const buf: ArrayBuffer = current;
          current = null;
          if (buf.byteLength >= 9) {
            const payload = new Uint8Array(buf, 9);
            const blob = new Blob([payload], { type: "image/jpeg" });
            try {
              const bitmap = await createImageBitmap(blob);
              const renderer = getRenderer();
              if (renderer && renderer.draw(bitmap, bitmap.width, bitmap.height)) {
                frameCountRef.current += 1;
                setHasRenderedFrame(true);
              }
              bitmap.close();
            } catch {
              // skip corrupt frame
            }
          }
          if (pendingJpegRef.current) {
            current = pendingJpegRef.current;
            pendingJpegRef.current = null;
          }
        }
      } finally {
        renderingJpegRef.current = false;
      }
    };

    ws.onopen = () => {
      if (disposed) return;
      authTimerRef.current = window.setTimeout(() => {
        if (disposed) return;
        setConnState((prev) => {
          if (prev !== "connecting") return prev;
          setStatusText("远端未返回认证结果，请检查对方是否在线或重新申请控制");
          return "error";
        });
        ws.close();
      }, 36000);
      if (target.authMode === "trusted") {
        setConnState("connecting");
        setStatusText("已连接，正在通过同账号免密票据进入...");
        ws.send(JSON.stringify({ type: "trusted_connect" }));
      } else if (target.authMode === "request") {
        setConnState("connecting");
        setStatusText("已连接，正在向对方发送远程控制申请...");
        ws.send(
          JSON.stringify({
            type: "request_control",
            requester_name: target.requesterName || "RemoteDesk 客户端",
          })
        );
      } else {
        setConnState("connecting");
        setStatusText("已连接，正在验证访问密码...");
        ws.send(JSON.stringify({ type: "auth", password: target.password }));
      }
    };

    ws.onmessage = (ev) => {
      if (disposed) return;
      if (typeof ev.data === "string") {
        try {
          const msg = JSON.parse(ev.data);
          if (msg.type === "waiting_approval") {
            setConnState("connecting");
            setStatusText(msg.message || "正在等待对方在右下角弹窗同意控制请求...");
          } else if (msg.type === "auth_result") {
            if (authTimerRef.current !== null) {
              window.clearTimeout(authTimerRef.current);
              authTimerRef.current = null;
            }
            if (msg.ok) {
              setConnState("connected");
              setRemoteName(msg.device_name || target.label);
              setStatusText(`${msg.width}×${msg.height}`);
              if (msg.width > 0 && msg.height > 0) {
                remoteDimsRef.current = { w: msg.width, h: msg.height };
                onRemoteDimensions?.(msg.width, msg.height);
                if (isStandaloneWindow && displayMode === "ratio") void snapWindowToRemoteRatio();
              }
              ws.send(
                JSON.stringify({
                  type: "stream_config",
                  ...(wallMode ? WALL_PRESETS[wallPresetRef.current] : PRESETS[presetRef.current]),
                  prefer_h264: preferH264Ref.current,
                })
              );
              if (!audioEnabledRef.current) ws.send(JSON.stringify({ type: "audio_control", enabled: false }));
              if (!wallMode) canvasRef.current?.focus();
            } else {
              setConnState("error");
              setStatusText(msg.message || "认证失败");
            }
          } else if (msg.type === "stream_capabilities") {
            // Capabilities are advisory. The host's encoder_stats message is
            // authoritative because hardware MFT support varies by GPU.
            setHostStatsTip(
              `上限 ${Number(msg.max_width || 0)}×${Number(msg.max_fps || 0)}Hz`
            );
          } else if (msg.type === "encoder_stats") {
            const encName = String(msg.encoder || "H.264");
            const shortTag = encName.startsWith("GPU")
              ? "GPU H.264"
              : encName.startsWith("MF ")
              ? "MF H.264"
              : encName.includes("H.264")
              ? "CPU H.264"
              : encName;
            setCodecLabel(shortTag);
            setHostStatsTip(`${Number(msg.width || 0)}×${Number(msg.height || 0)} · ${Number(msg.fps || 0)}Hz`);
          } else if (msg.type === "clipboard_text" && typeof msg.text === "string") {
            if (clipboardSyncRef.current && msg.text && msg.text !== lastSyncedClipRef.current) {
              lastSyncedClipRef.current = msg.text;
              void invoke("write_local_clipboard", { text: msg.text }).catch(() => {
                navigator.clipboard.writeText(msg.text).catch(() => {});
              });
            }
          } else if (msg.type === "input_state") {
            setLocalOverride(Boolean(msg.local_override));
          } else if (msg.type === "file_ack") {
            setFileTransfer((prev) =>
              prev
                ? {
                    ...prev,
                    percent: 100,
                    status: msg.ok
                      ? `已保存: ${msg.saved_path || "桌面/RemoteDesk-Files"}`
                      : msg.message || "传输失败",
                    done: true,
                  }
                : null
            );
            window.setTimeout(() => {
              setFileTransfer((cur) => (cur?.done ? null : cur));
            }, 4000);
          } else if (msg.type === "pong" && typeof msg.ts === "number") {
            setRtt(Math.max(1, Date.now() - msg.ts));
          } else if (msg.type === "error") {
            if (authTimerRef.current !== null) {
              window.clearTimeout(authTimerRef.current);
              authTimerRef.current = null;
            }
            setConnState("error");
            setStatusText(msg.message || "远端发生错误");
          }
        } catch {
          // ignore
        }
        return;
      }

      if (ev.data instanceof ArrayBuffer) {
        const buf = ev.data;
        bytesRecvRef.current += buf.byteLength;
        if (buf.byteLength < 6) return;
        const view = new DataView(buf);
        const codec = view.getUint8(0);

        // 10 = PCM16 Audio frame: [10][sample_rate:4][channels:1][pcm16_le...]
        if (codec === 10) {
          if (!audioEnabledRef.current) return;
          const sampleRate = view.getUint32(1, false);
          const channels = view.getUint8(5);
          if (sampleRate < 8000 || channels < 1 || channels > 2) return;
          const pcmBytes = buf.byteLength - 6;
          const frameCount = Math.floor(pcmBytes / (channels * 2));
          if (frameCount <= 0) return;

          if (!audioCtxRef.current || audioCtxRef.current.state === "closed") {
            try {
              audioCtxRef.current = new AudioContext({ sampleRate });
              nextAudioTimeRef.current = 0;
            } catch {
              return;
            }
          }
          const ctx = audioCtxRef.current;
          if (ctx.state === "suspended") {
            ctx.resume().catch(() => {});
          }

          const audioBuf = ctx.createBuffer(channels, frameCount, sampleRate);
          const pcmView = new DataView(buf, 6);
          for (let ch = 0; ch < channels; ch++) {
            const chanData = audioBuf.getChannelData(ch);
            for (let i = 0; i < frameCount; i++) {
              const sample = pcmView.getInt16((i * channels + ch) * 2, true);
              chanData[i] = sample / 32768;
            }
          }

          const src = ctx.createBufferSource();
          src.buffer = audioBuf;
          src.connect(ctx.destination);

          const now = ctx.currentTime;
          if (nextAudioTimeRef.current < now || nextAudioTimeRef.current > now + 0.18) {
            nextAudioTimeRef.current = now + 0.02;
          }
          src.start(nextAudioTimeRef.current);
          nextAudioTimeRef.current += audioBuf.duration;
          return;
        }

        if (buf.byteLength < 9) return;
        const width = view.getUint32(1, false);
        const height = view.getUint32(5, false);

        if (codec === 2 || codec === 3) {
          // H.264 Key (2) or Delta (3)
          h264PacketsRecvRef.current += 1;
          const isKey = codec === 2;
          const payload = new Uint8Array(buf, 9);
          const allNals = splitAnnexBNals(payload);
          if (allNals.length === 0) return;

          if (isKey) {
            const sps = allNals.find((n) => (n[0] & 0x1f) === 7);
            const pps = allNals.find((n) => (n[0] & 0x1f) === 8);
            if (sps && pps && sps.length >= 4) {
              const { codec: avcCodec, description } = buildAvcC(sps, pps);
              const dec = ensureH264Decoder(avcCodec, description, width, height);
              if (!dec) return;
              waitingKeyFrameRef.current = false;
            } else if (!decoderRef.current || decoderRef.current.state !== "configured") {
              return;
            }
          } else if (waitingKeyFrameRef.current) {
            return;
          }

          // Filter out AUD (9), SPS (7), PPS (8) when feeding AVCC chunk
          const sliceNals = allNals.filter((n) => {
            const t = n[0] & 0x1f;
            return t !== 9 && t !== 7 && t !== 8;
          });
          if (sliceNals.length === 0) return;

          const dec = decoderRef.current;
          if (!dec || dec.state !== "configured") return;
          if (!isKey && dec.decodeQueueSize > 10) {
            waitingKeyFrameRef.current = true;
            return;
          }

          try {
            h264TimestampRef.current += 16_666;
            dec.decode(
              new EncodedVideoChunk({
                type: isKey ? "key" : "delta",
                timestamp: h264TimestampRef.current,
                data: nalsToAvcc(sliceNals),
              })
            );
          } catch {
            waitingKeyFrameRef.current = true;
          }
          return;
        }

        if (codec === 1) {
          setCodecLabel("JPEG");
          if (renderingJpegRef.current) {
            pendingJpegRef.current = buf;
            return;
          }
          void renderJpegBuffer(buf);
        }
      }
    };

    ws.onerror = () => {
      if (disposed) return;
      if (authTimerRef.current !== null) {
        window.clearTimeout(authTimerRef.current);
        authTimerRef.current = null;
      }
      setConnState((prev) => {
        if (prev === "error") return prev;
        setStatusText("连接失败，请确认目标在线且网络可达");
        return "error";
      });
    };

    ws.onclose = () => {
      if (disposed) return;
      if (authTimerRef.current !== null) {
        window.clearTimeout(authTimerRef.current);
        authTimerRef.current = null;
      }
      setConnState((prev) => {
        if (prev === "error") return prev;
        setStatusText(
          prev === "connected"
            ? "远端连接已断开"
            : "远端在认证或控制申请阶段关闭了连接"
        );
        return "error";
      });
    };

    let noOutputTicks = 0;
    const statsTimer = window.setInterval(() => {
      setFps(frameCountRef.current);
      frameCountRef.current = 0;
      setBandwidth(formatBandwidth(bytesRecvRef.current));
      bytesRecvRef.current = 0;
      setRxPackets(h264PacketsRecvRef.current);
      // Auto-fallback to JPEG if H.264 packets arrive for 2s with 0 decoded frames
      if (preferH264Ref.current && h264PacketsRecvRef.current >= 2 && h264FramesOutRef.current === 0) {
        noOutputTicks += 1;
        if (noOutputTicks >= 2) {
          fallbackToJpeg();
        }
      } else {
        noOutputTicks = 0;
      }
      if (ws.readyState === WebSocket.OPEN) {
        ws.send(JSON.stringify({ type: "ping", ts: Date.now() }));
      }
    }, 1000);

    const syncLocalClipboard = async () => {
      if (disposed || !clipboardSyncRef.current || ws.readyState !== WebSocket.OPEN) return;
      try {
        const text = await invoke<string | null>("read_local_clipboard");
        if (text && text !== lastSyncedClipRef.current) {
          lastSyncedClipRef.current = text;
          ws.send(JSON.stringify({ type: "clipboard_text", text }));
        }
      } catch {
        // ignore outside Tauri
      }
    };

    const clipTimer = window.setInterval(() => {
      void syncLocalClipboard();
    }, 650);
    const onWinFocus = () => {
      void syncLocalClipboard();
    };
    window.addEventListener("focus", onWinFocus);

    return () => {
      disposed = true;
      window.clearInterval(statsTimer);
      if (authTimerRef.current !== null) {
        window.clearTimeout(authTimerRef.current);
        authTimerRef.current = null;
      }
      window.clearInterval(clipTimer);
      window.removeEventListener("focus", onWinFocus);
      if (audioCtxRef.current) {
        audioCtxRef.current.close().catch(() => {});
        audioCtxRef.current = null;
      }
      closeDecoder();
      ws.onopen = null;
      ws.onmessage = null;
      ws.onerror = null;
      ws.onclose = null;
      ws.close();
      wsRef.current = null;
    };
  }, [target]);

  useEffect(() => {
    const changed = wallPresetRef.current !== wallPreset;
    wallPresetRef.current = wallPreset;
    const ws = wsRef.current;
    if (!wallMode || connState !== "connected" || ws?.readyState !== WebSocket.OPEN) return;
    if (changed) {
      ws.send(JSON.stringify({
        type: "stream_config",
        ...WALL_PRESETS[wallPreset],
        prefer_h264: preferH264Ref.current,
      }));
    }
  }, [wallMode, wallPreset, connState]);

  useEffect(() => {
    if (wallMode === "control" && connState === "connected") canvasRef.current?.focus();
  }, [wallMode, connState]);

  const releaseWallInputs = useCallback(() => {
    const ws = wsRef.current;
    if (ws?.readyState === WebSocket.OPEN) {
      for (const event of heldInputs.current.values()) {
        ws.send(JSON.stringify({ type: "input", event }));
      }
    }
    heldInputs.current.clear();
  }, []);

  React.useLayoutEffect(() => {
    if (wallMode === "control") return releaseWallInputs;
  }, [wallMode, releaseWallInputs]);

  const releaseInputs = useCallback(() => {
    heldModifiers.current.clear();
    const socket = wsRef.current;
    if (connState === "connected" && socket?.readyState === WebSocket.OPEN) {
      socket.send(JSON.stringify({ type: "release_inputs" }));
    }
  }, [connState]);

  const releaseAllInputs = useCallback(() => {
    releaseInputs();
    releaseWallInputs();
  }, [releaseInputs, releaseWallInputs]);

  useEffect(() => {
    window.addEventListener("blur", releaseAllInputs);
    return () => window.removeEventListener("blur", releaseAllInputs);
  }, [releaseAllInputs]);

  const sendInput = (event: Record<string, unknown>) => {
    const ws = wsRef.current;
    if (!inputEnabled || !ws || ws.readyState !== WebSocket.OPEN || connState !== "connected") {
      return;
    }
    if (wallMode === "preview" && !["mouse_move", "mouse_down", "mouse_up", "mouse_wheel"].includes(String(event.kind))) return;
    if (wallMode === "control") {
      if (!hasRenderedFrame) return;
      const id = String(event.code ?? event.button);
      if (event.kind === "key_down" || event.kind === "mouse_down") {
        const kind = event.kind === "key_down" ? "key_up" : "mouse_up";
        heldInputs.current.set(id, { ...event, kind });
      } else if (event.kind === "key_up" || event.kind === "mouse_up") {
        if (!heldInputs.current.delete(id)) return;
      }
    }
    ws.send(JSON.stringify({ type: "input", event }));
  };

  const reconcileModifiers = (event: React.KeyboardEvent | React.MouseEvent) => {
    for (const [code, key] of heldModifiers.current) {
      if (!event.getModifierState(key)) {
        sendInput({ kind: "key_up", key, code });
        heldModifiers.current.delete(code);
      }
    }
  };

  const getNormalizedCoords = (e: React.MouseEvent<HTMLCanvasElement>) => {
    const canvas = e.currentTarget;
    const rect = canvas.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0) return { x: 0, y: 0 };

    const videoW = canvas.width || rect.width;
    const videoH = canvas.height || rect.height;
    const videoAspect = videoW / videoH;
    const boxAspect = rect.width / rect.height;

    let drawW = rect.width;
    let drawH = rect.height;
    if (boxAspect > videoAspect) {
      drawH = rect.height;
      drawW = drawH * videoAspect;
    } else {
      drawW = rect.width;
      drawH = drawW / videoAspect;
    }

    const offsetX = (rect.width - drawW) / 2;
    const offsetY = (rect.height - drawH) / 2;
    const x = (e.clientX - rect.left - offsetX) / drawW;
    const y = (e.clientY - rect.top - offsetY) / drawH;
    return {
      x: Math.min(1, Math.max(0, x)),
      y: Math.min(1, Math.max(0, y)),
    };
  };

  const handleMouseMove = (e: React.MouseEvent<HTMLCanvasElement>) => {
    const now = performance.now();
    if (now - lastMoveSentRef.current < 16) return;
    lastMoveSentRef.current = now;
    const { x, y } = getNormalizedCoords(e);
    sendInput({ kind: "mouse_move", x, y });
  };

  const handleMouseDown = (e: React.MouseEvent<HTMLCanvasElement>) => {
    e.preventDefault();
    canvasRef.current?.focus();
    reconcileModifiers(e);
    if (audioCtxRef.current && audioCtxRef.current.state === "suspended") {
      audioCtxRef.current.resume().catch(() => {});
    }
    const button = mapMouseButton(e.button);
    if (!button) return;
    const { x, y } = getNormalizedCoords(e);
    sendInput({ kind: "mouse_down", button, x, y });
  };

  const handleMouseUp = (e: React.MouseEvent<HTMLCanvasElement>) => {
    e.preventDefault();
    const button = mapMouseButton(e.button);
    if (!button) return;
    const { x, y } = getNormalizedCoords(e);
    sendInput({ kind: "mouse_up", button, x, y });
  };

  const handleWheel = (e: React.WheelEvent<HTMLCanvasElement>) => {
    e.preventDefault();
    sendInput({
      kind: "mouse_wheel",
      delta_x: Math.round(e.deltaX),
      delta_y: Math.round(e.deltaY),
    });
  };

  const handleKeyDown = (e: React.KeyboardEvent<HTMLCanvasElement>) => {
    e.preventDefault();
    if (!inputEnabled || connState !== "connected") return;
    reconcileModifiers(e);
    if (e.key === "Meta" || e.key === "Control" || e.key === "Alt" || e.key === "Shift") {
      heldModifiers.current.set(e.code, e.key);
    }
    sendInput({ kind: "key_down", key: e.key, code: e.code });
  };

  const handleKeyUp = (e: React.KeyboardEvent<HTMLCanvasElement>) => {
    e.preventDefault();
    heldModifiers.current.delete(e.code);
    sendInput({ kind: "key_up", key: e.key, code: e.code });
  };

  const changePreset = (next: QualityPreset) => {
    presetRef.current = next;
    setPreset(next);
    if (wallMode) {
      onWallQualityChange?.(next);
      return;
    }
    const ws = wsRef.current;
    if (ws && ws.readyState === WebSocket.OPEN) {
      ws.send(
        JSON.stringify({
          type: "stream_config",
          ...PRESETS[next],
          prefer_h264: preferH264Ref.current,
        })
      );
    }
  };

  const sendFilesToHost = async (files: FileList | File[]) => {
    const ws = wsRef.current;
    if (!ws || ws.readyState !== WebSocket.OPEN || connState !== "connected") return;
    const list = Array.from(files);
    if (list.length === 0) return;

    const encoder = new TextEncoder();
    const CHUNK_SIZE = 128 * 1024;

    for (const file of list) {
      const transferId = `f${Date.now().toString(36)}${Math.random().toString(36).slice(2, 6)}`;
      const idBytes = encoder.encode(transferId);

      setFileTransfer({
        name: file.name,
        percent: 0,
        status: "正在传输...",
        done: false,
      });

      ws.send(
        JSON.stringify({
          type: "file_start",
          transfer_id: transferId,
          name: file.name,
          size: file.size,
        })
      );

      let offset = 0;
      while (offset < file.size) {
        if (ws.readyState !== WebSocket.OPEN) return;
        // Backpressure so large files never flood WebSocket send buffer
        while (ws.bufferedAmount > 2 * 1024 * 1024) {
          await new Promise((r) => window.setTimeout(r, 15));
          if (ws.readyState !== WebSocket.OPEN) return;
        }
        const slice = file.slice(offset, offset + CHUNK_SIZE);
        const chunkBuf = new Uint8Array(await slice.arrayBuffer());
        const packet = new Uint8Array(2 + idBytes.length + chunkBuf.length);
        packet[0] = 20; // FILE_CHUNK_MAGIC
        packet[1] = idBytes.length;
        packet.set(idBytes, 2);
        packet.set(chunkBuf, 2 + idBytes.length);
        ws.send(packet);

        offset += chunkBuf.length;
        const pct = file.size > 0 ? Math.min(99, Math.round((offset / file.size) * 100)) : 99;
        setFileTransfer({
          name: file.name,
          percent: pct,
          status: `正在传输 ${pct}%`,
          done: false,
        });
      }

      ws.send(JSON.stringify({ type: "file_end", transfer_id: transferId }));
    }
  };

  const handleHudDragStart = (e: React.MouseEvent) => {
    if (e.button !== 0) return;
    e.preventDefault();
    e.stopPropagation();
    const stageEl = stageRef.current;
    const hudEl = hudRef.current;
    if (!stageEl || !hudEl) return;

    const stageRect = stageEl.getBoundingClientRect();
    const hudRect = hudEl.getBoundingClientRect();
    const originX = hudPos ? hudPos.x : hudRect.left - stageRect.left;
    const originY = hudPos ? hudPos.y : hudRect.top - stageRect.top;

    hudDragRef.current = {
      startX: e.clientX,
      startY: e.clientY,
      originX,
      originY,
      moved: false,
    };

    const onMove = (ev: MouseEvent) => {
      const d = hudDragRef.current;
      const st = stageRef.current;
      const hd = hudRef.current;
      if (!d || !st || !hd) return;
      const dx = ev.clientX - d.startX;
      const dy = ev.clientY - d.startY;
      if (Math.abs(dx) > 3 || Math.abs(dy) > 3) {
        d.moved = true;
      }
      const maxX = Math.max(8, st.clientWidth - hd.offsetWidth - 8);
      const maxY = Math.max(8, st.clientHeight - hd.offsetHeight - 8);
      setHudPos({
        x: Math.min(maxX, Math.max(8, d.originX + dx)),
        y: Math.min(maxY, Math.max(8, d.originY + dy)),
      });
    };

    const onUp = () => {
      window.removeEventListener("mousemove", onMove);
      window.removeEventListener("mouseup", onUp);
      window.setTimeout(() => {
        hudDragRef.current = null;
      }, 0);
    };

    window.addEventListener("mousemove", onMove);
    window.addEventListener("mouseup", onUp);
  };

  useEffect(() => {
    const clampHud = () => {
      const st = stageRef.current;
      const hd = hudRef.current;
      if (!st || !hd) return;
      setHudPos((prev) => {
        if (!prev) return prev;
        const maxX = Math.max(8, st.clientWidth - hd.offsetWidth - 8);
        const maxY = Math.max(8, st.clientHeight - hd.offsetHeight - 8);
        const nextX = Math.min(maxX, Math.max(8, prev.x));
        const nextY = Math.min(maxY, Math.max(8, prev.y));
        if (nextX === prev.x && nextY === prev.y) return prev;
        return { x: nextX, y: nextY };
      });
    };
    clampHud();
    window.addEventListener("resize", clampHud);
    return () => window.removeEventListener("resize", clampHud);
  }, [hudExpanded]);

  const toggleFullscreen = async () => {
    if (isStandaloneWindow) {
      try {
        const win = getCurrentWindow();
        const next = !(await win.isFullscreen());
        await win.setFullscreen(next);
        setIsFullscreen(next);
        return;
      } catch {
        // fallback to DOM fullscreen
      }
    }
    if (!document.fullscreenElement) {
      containerRef.current?.requestFullscreen().catch(() => {});
      setIsFullscreen(true);
    } else {
      document.exitFullscreen().catch(() => {});
      setIsFullscreen(false);
    }
  };

  return (
    <div className="session-window" ref={containerRef}>
      {!wallMode && !isFullscreen && (
        <Titlebar subtitle={`${remoteName} · ${target.mode === "lan" ? "局域网" : "公网中继"}`} />
      )}

      <div
        ref={stageRef}
        className="session-stage"
        onDragOver={(e) => {
          e.preventDefault();
          if (!wallMode && connState === "connected") setIsDragOver(true);
        }}
        onDragLeave={(e) => {
          if (e.currentTarget === e.target) setIsDragOver(false);
        }}
        onDrop={(e) => {
          e.preventDefault();
          setIsDragOver(false);
          if (wallMode) return;
          if (e.dataTransfer.files && e.dataTransfer.files.length > 0) {
            void sendFilesToHost(e.dataTransfer.files);
          }
        }}
      >
        {wallMode && <div className="wall-hud-reveal" aria-hidden="true" />}
        <input
          ref={fileInputRef}
          type="file"
          multiple
          style={{ display: "none" }}
          onChange={(e) => {
            if (e.target.files && e.target.files.length > 0) {
              void sendFilesToHost(e.target.files);
              e.target.value = "";
            }
          }}
        />
        {/* Draggable Inline Expandable Glass HUD */}
        <div
          ref={hudRef}
          className={`hud-dock ${wallMode ? "hud-wall" : ""} ${hudPinned || hudExpanded ? "hud-pinned" : ""} ${hudPos ? "hud-free" : ""}`}
          style={hudPos ? { left: hudPos.x, top: hudPos.y } : undefined}
          onMouseEnter={() => setHudPinned(true)}
          onMouseLeave={() => setHudPinned(false)}
          onMouseDown={(e) => e.stopPropagation()}
        >
          <div className="hud-pill">
            <div
              className="hud-drag-handle"
              onMouseDown={onWallHudDragStart ?? handleHudDragStart}
              title="按住拖动工具栏位置"
            >
              <IconGrip size={12} />
            </div>

            <span
              className={`dot ${
                localOverride
                  ? "dot-warn"
                  : connState === "connected"
                  ? "dot-ok"
                  : "dot-err"
              }`}
            />
            {localOverride && (
              <span className="hud-warn" title="被控端本地鼠标正在操作，已自动礼让">
                对方操作中
              </span>
            )}
            <span
              className="hud-stat mono"
              aria-label={`${remoteName} · ${codecLabel}${rtt !== null ? ` · ${rtt}ms` : ""} · ${bandwidth}`}
            >
              {hudExpanded
                ? `${fps} FPS${rtt !== null ? ` · ${rtt}ms` : ""} · ${bandwidth}`
                : `${fps} FPS`}
            </span>
            {!wallMode && (hudExpanded || hostStatsTip) && (
              <span className="hud-stream-info mono" title={hostStatsTip || codecLabel}>
                {hostStatsTip || `${codecLabel} · ${fps} FPS · ${bandwidth}`}
              </span>
            )}

            {hudExpanded && (
              <>
                <button
                  type="button"
                  className="hud-codec mono"
                  style={{ cursor: "pointer", border: "none" }}
                  title={`${hostStatsTip || codecLabel}（点击切换 H.264 / JPEG 模式）`}
                  onClick={() => {
                    const nextH264 = !preferH264Ref.current && typeof VideoDecoder !== "undefined";
                    preferH264Ref.current = nextH264;
                    setCodecLabel(nextH264 ? "H.264" : "JPEG");
                    if (wsRef.current?.readyState === WebSocket.OPEN) {
                      wsRef.current.send(
                        JSON.stringify({
                          type: "stream_config",
                          ...PRESETS[presetRef.current],
                          prefer_h264: nextH264,
                        })
                      );
                    }
                  }}
                >
                  {codecLabel}
                </button>
                <span className="hud-sep" />
                <div className="hud-seg" title="画质档位">
                  {(Object.keys(PRESETS) as QualityPreset[]).map((k) => (
                    <button
                      key={k}
                      className={`hud-seg-btn ${preset === k ? "active" : ""}`}
                      onClick={() => changePreset(k)}
                    >
                      {PRESETS[k].label}
                    </button>
                  ))}
                </div>
                <div className="hud-seg" title="窗口显示比例">
                  <button
                    className={`hud-seg-btn ${displayMode === "fill" ? "active" : ""}`}
                    onClick={() => setDisplayMode("fill")}
                  >
                    填充
                  </button>
                  <button
                    className={`hud-seg-btn ${displayMode === "ratio" ? "active" : ""}`}
                    onClick={() => {
                      if (displayMode === "ratio") setDisplayMode("fill");
                      else void snapWindowToRemoteRatio();
                    }}
                  >比例</button>
                </div>
              </>
            )}

            <span className="hud-sep" />

            <button
              className={`hud-icon-btn ${inputEnabled ? "hud-icon-active" : ""}`}
              onClick={() => {
                if (inputEnabled) releaseInputs();
                setInputEnabled(!inputEnabled);
              }}
              title={inputEnabled ? "键鼠控制：已开启（点击切换仅观看）" : "仅观看模式（点击恢复控制）"}
            >
              <IconMouse size={13} />
            </button>
            <button
              className={`hud-icon-btn ${audioEnabled ? "hud-icon-active" : ""}`}
              onClick={() => {
                const next = !audioEnabled;
                audioEnabledRef.current = next;
                setAudioEnabled(next);
                if (next && audioCtxRef.current?.state === "suspended") {
                  audioCtxRef.current.resume().catch(() => {});
                }
                if (wsRef.current?.readyState === WebSocket.OPEN) {
                  wsRef.current.send(JSON.stringify({ type: "audio_control", enabled: next }));
                }
              }}
              title={audioEnabled ? "远程声音：已开启（点击静音）" : "远程声音：已静音（点击开启）"}
            >
              {audioEnabled ? <IconVolumeOn size={13} /> : <IconVolumeOff size={13} />}
            </button>

            {hudExpanded && (
              <>
                <button
                  className={`hud-icon-btn ${clipboardSync ? "hud-icon-active" : ""}`}
                  onClick={() => {
                    const next = !clipboardSync;
                    clipboardSyncRef.current = next;
                    setClipboardSync(next);
                  }}
                  title={clipboardSync ? "双向剪贴板同步：已开启" : "双向剪贴板同步：已关闭"}
                >
                  <IconClipboard size={13} />
                </button>
                <button
                  className="hud-icon-btn"
                  onClick={() => fileInputRef.current?.click()}
                  title="发送文件到远端桌面（也可直接拖入窗口）"
                >
                  <IconUpload size={13} />
                </button>
              </>
            )}

            <button className="hud-icon-btn" onClick={toggleFullscreen} title="全屏窗口">
              <IconMaximize size={13} />
            </button>
            <button
              className={`hud-icon-btn ${hudExpanded ? "hud-icon-active" : ""}`}
              onClick={() => setHudExpanded((v) => !v)}
              title={hudExpanded ? "收起更多选项" : "展开更多选项（画质、比例、剪贴板、传文件）"}
            >
              {hudExpanded ? <IconCollapse size={13} /> : <IconExpand size={13} />}
            </button>
            <button className="hud-icon-btn hud-disconnect" onClick={onClose} title="断开连接">
              <IconPower size={13} />
            </button>
          </div>
        </div>

        {wallMode && (connState !== "connected" || !hasRenderedFrame) && (
          <div className="session-overlay wall-status" role="status">
            {connState === "connected" ? "等待远端画面" : statusText}
          </div>
        )}

        {!wallMode && connState !== "connected" && (
          <div className="session-overlay">
            <div className="modal-box">
              <div className="modal-title">
                {connState === "connecting" ? "正在建立远程桌面会话" : "会话已中断"}
              </div>
              <p className="modal-desc">{statusText}</p>
              <div className="modal-actions">
                <button className="desk-btn desk-btn-primary" onClick={onClose}>
                  {isStandaloneWindow ? "关闭窗口" : "返回主界面"}
                </button>
              </div>
            </div>
          </div>
        )}

        {!wallMode && connState === "connected" && !hasRenderedFrame && (
          <div className="session-overlay">
            <div className="modal-box">
              <div className="modal-title">已连接，正在等待远端首帧画面...</div>
              <p className="modal-desc mono">
                编码: {codecLabel} · 已收视频包: {rxPackets}
                {hostStatsTip ? ` · ${hostStatsTip}` : ""}
              </p>
              <div className="modal-actions">
                <button
                  className="desk-btn desk-btn-subtle"
                  onClick={() => {
                    preferH264Ref.current = false;
                    setCodecLabel("JPEG");
                    wsRef.current?.send(
                      JSON.stringify({
                        type: "stream_config",
                        ...PRESETS[presetRef.current],
                        prefer_h264: false,
                      })
                    );
                  }}
                >
                  切换 JPEG 兼容模式
                </button>
              </div>
            </div>
          </div>
        )}

        {isDragOver && (
          <div className="drop-overlay">
            <div className="drop-card">
              <IconUpload size={26} />
              <div>松开鼠标，将文件发送到远端桌面</div>
              <span className="muted">保存位置：远端桌面 / RemoteDesk-Files</span>
            </div>
          </div>
        )}

        {fileTransfer && (
          <div className="transfer-toast">
            <div className="transfer-head">
              <span className="transfer-name">{fileTransfer.name}</span>
              <span className="mono">{fileTransfer.percent}%</span>
            </div>
            <div className="transfer-bar-track">
              <div className="transfer-bar-fill" style={{ width: `${fileTransfer.percent}%` }} />
            </div>
            <div className="transfer-status">{fileTransfer.status}</div>
          </div>
        )}

        <canvas
          ref={canvasRef}
          tabIndex={wallMode === "preview" ? -1 : 0}
          className="remote-canvas remote-canvas-contain"
          onContextMenu={(e) => e.preventDefault()}
          onPointerDown={(event) => event.currentTarget.setPointerCapture(event.pointerId)}
          onPointerCancel={releaseAllInputs}
          onMouseMove={handleMouseMove}
          onMouseDown={handleMouseDown}
          onMouseUp={handleMouseUp}
          onBlur={releaseAllInputs}
          onWheel={handleWheel}
          onKeyDown={handleKeyDown}
          onKeyUp={handleKeyUp}
        />
      </div>
    </div>
  );
};
