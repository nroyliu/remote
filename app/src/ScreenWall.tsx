import { useEffect, useLayoutEffect, useRef, useState, type MouseEvent, type PointerEvent } from "react";
import { RemoteSessionView, WALL_PRESETS, type WallQuality } from "./RemoteSessionView";
import type { SessionTarget } from "./types";

export interface WallSession {
  id: string;
  target: SessionTarget;
}

const PENDING_TARGET_KEY = "remotedesk_wall_pending_target_v1";
const MIN_WIDTH = 240;
const MIN_HEIGHT = 160;
const GAP = 8;
const REMOTE_ASPECT = 16 / 9;

interface Bounds {
  left: number;
  top: number;
  width: number;
  height: number;
}

export function ScreenWall() {
  const [sessions, setSessions] = useState<WallSession[]>([]);
  const [controlled, setControlled] = useState<string | null>(null);
  const [layouts, setLayouts] = useState<Record<string, Bounds>>({});
  const [stack, setStack] = useState<string[]>([]);
  const quality = useRef(new Map<string, WallQuality>());
  const aspects = useRef(new Map<string, number>());
  const [qualityVersion, setQualityVersion] = useState(0);
  const drag = useRef<{ id: string; x: number; y: number; left: number; top: number } | null>(null);
  const grid = useRef<HTMLDivElement>(null);
  const [size, setSize] = useState({ width: 0, height: 0 });
  const [layoutMode, setLayoutMode] = useState<"grid" | "focus">("grid");

  useEffect(() => {
    function takePendingTarget() {
      const payload = localStorage.getItem(PENDING_TARGET_KEY);
      if (!payload) return;
      localStorage.removeItem(PENDING_TARGET_KEY);
      try {
        const session = JSON.parse(payload) as WallSession;
        setSessions(previous => previous.some(item => item.id === session.id) ? previous : [...previous, session]);
      } catch {
        // Ignore malformed handoff data.
      }
    }
    takePendingTarget();
    window.addEventListener("storage", takePendingTarget);
    const poll = window.setInterval(takePendingTarget, 300);
    return () => {
      window.removeEventListener("storage", takePendingTarget);
      window.clearInterval(poll);
    };
  }, []);

  useLayoutEffect(() => {
    const element = grid.current;
    if (!element) return;
    const observer = new ResizeObserver(([entry]) => setSize({
      width: entry.contentRect.width,
      height: entry.contentRect.height,
    }));
    observer.observe(element);
    return () => observer.disconnect();
  }, []);

  const mainId = controlled || sessions[0]?.id;
  const columns = Math.max(1, Math.ceil(Math.sqrt(sessions.length)));
  const rows = Math.max(1, Math.ceil(sessions.length / columns));
  const width = Math.max(MIN_WIDTH, Math.floor((size.width + GAP) / columns) - GAP);
  const height = width / REMOTE_ASPECT;

  function remove(id: string) {
    if (controlled === id) setControlled(null);
    setSessions(previous => previous.filter(item => item.id !== id));
  }

  function beginResize(event: PointerEvent, id: string, bounds: Bounds) {
    if (event.button !== 0) return;
    event.preventDefault();
    event.stopPropagation();
    const element = event.currentTarget;
    element.setPointerCapture(event.pointerId);
    const startX = event.clientX;
    const startY = event.clientY;
    function move(rawEvent: Event) {
      const moveEvent = rawEvent as globalThis.PointerEvent;
      setLayouts(previous => ({
        ...previous,
        [id]: {
          ...bounds,
          width: Math.max(MIN_WIDTH, bounds.width + moveEvent.clientX - startX),
          height: Math.max(MIN_HEIGHT, (bounds.width + moveEvent.clientX - startX) / (aspects.current.get(id) ?? REMOTE_ASPECT)),
        },
      }));
    }
    element.addEventListener("pointermove", move);
    const stop = () => element.removeEventListener("pointermove", move);
    element.addEventListener("pointerup", stop, { once: true });
    element.addEventListener("pointercancel", stop, { once: true });
  }

  function beginHudDrag(event: MouseEvent, id: string, bounds: Bounds) {
    if (event.button !== 0) return;
    event.preventDefault();
    event.stopPropagation();
    drag.current = { id, x: event.clientX, y: event.clientY, left: bounds.left, top: bounds.top };
    const move = (moveEvent: globalThis.MouseEvent) => {
      const active = drag.current;
      if (!active || active.id !== id) return;
      setLayouts(previous => ({
        ...previous,
        [id]: {
          ...(previous[id] ?? bounds),
          left: Math.max(0, active.left + moveEvent.clientX - active.x),
          top: Math.max(0, active.top + moveEvent.clientY - active.y),
        },
      }));
    };
    const stop = () => {
      drag.current = null;
      window.removeEventListener("mousemove", move);
      window.removeEventListener("mouseup", stop);
    };
    window.addEventListener("mousemove", move);
    window.addEventListener("mouseup", stop);
  }

  const arrange = () => setLayouts({});
  const moveOrder = (direction: -1 | 1) => {
    if (!controlled) return;
    setSessions(previous => {
      const index = previous.findIndex(item => item.id === controlled);
      const nextIndex = Math.max(0, Math.min(previous.length - 1, index + direction));
      if (index < 0 || index === nextIndex) return previous;
      const next = [...previous];
      [next[index], next[nextIndex]] = [next[nextIndex], next[index]];
      return next;
    });
  };

  return <div className="wall-shell">
  <main className="wall-canvas" ref={grid}>
    {sessions.map((session, index) => {
      const { id, target } = session;
      const focusedLayout = layoutMode === "focus" && mainId;
      const aspect = aspects.current.get(id) ?? REMOTE_ASPECT;
      const thumbWidth = Math.max(160, Math.floor(size.width * 0.24 - GAP));
      const thumbHeight = thumbWidth / aspect;
      const mainWidth = Math.max(MIN_WIDTH, size.width - thumbWidth - GAP);
      const mainHeight = mainWidth / aspect;
      const bounds = layouts[id] ?? (focusedLayout
        ? id === mainId
          ? { left: 0, top: Math.max(0, (size.height - mainHeight) / 2), width: mainWidth, height: mainHeight }
          : { left: size.width - thumbWidth, top: (sessions.filter(item => item.id !== mainId).findIndex(item => item.id === id)) * (thumbHeight + GAP), width: thumbWidth, height: thumbHeight }
        : {
          left: (index % columns) * (width + GAP),
          top: Math.floor(index / columns) * (height + GAP),
          width,
          height: width / (aspects.current.get(id) ?? REMOTE_ASPECT),
        });
      const isControlled = controlled === id;
      return <section key={id} data-quality-version={qualityVersion} className={`wall-screen ${isControlled ? "wall-screen-controlled" : ""}`}
        style={{ ...bounds, zIndex: stack.indexOf(id) + 1 }}
        onMouseDownCapture={() => {
          setControlled(id);
          setStack(previous => [...previous.filter(item => item !== id), id]);
        }}>
        <RemoteSessionView target={target} onClose={() => remove(id)}
          wallMode={isControlled ? "control" : "preview"} wallQuality={quality.current.get(id) ?? "auto"}
          onWallHudDragStart={event => beginHudDrag(event, id, bounds)}
          onWallQualityChange={next => {
            quality.current.set(id, next);
            setQualityVersion(version => version + 1);
          }}
          onRemoteDimensions={(remoteWidth, remoteHeight) => {
            if (remoteWidth <= 0 || remoteHeight <= 0) return;
            const aspect = remoteWidth / remoteHeight;
            aspects.current.set(id, aspect);
            setLayouts(previous => previous[id]
              ? { ...previous, [id]: { ...previous[id], height: previous[id].width / aspect } }
              : previous);
            setQualityVersion(version => version + 1);
          }} />
        <div className="wall-resize" title="调整画面尺寸" onPointerDown={event => beginResize(event, id, bounds)} />
      </section>;
    })}
  </main>
  <footer className="wall-toolbar" aria-label="屏幕墙布局操作">
    <button className={layoutMode === "grid" ? "active" : ""} onClick={() => {
      setLayoutMode("grid");
      setLayouts({});
    }}>网格</button>
    <button className={layoutMode === "focus" ? "active" : ""} onClick={() => {
      setLayoutMode("focus");
      setLayouts({});
    }}>主画面</button>
    <button onClick={arrange}>一键排版</button>
    <span className="wall-toolbar-sep" />
    <button disabled={!controlled} onClick={() => moveOrder(-1)} title="上移当前屏幕">↑</button>
    <button disabled={!controlled} onClick={() => moveOrder(1)} title="下移当前屏幕">↓</button>
    <span className="wall-toolbar-hint">点击画面切换控制焦点</span>
  </footer>
  </div>;
}

export { PENDING_TARGET_KEY };
