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
  const [qualityVersion, setQualityVersion] = useState(0);
  const drag = useRef<{ id: string; x: number; y: number; left: number; top: number } | null>(null);
  const grid = useRef<HTMLDivElement>(null);
  const [size, setSize] = useState({ width: 0, height: 0 });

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

  const columns = Math.max(1, Math.ceil(Math.sqrt(sessions.length)));
  const rows = Math.max(1, Math.ceil(sessions.length / columns));
  const width = Math.max(240, Math.floor((size.width + GAP) / columns) - GAP);
  const height = Math.max(160, Math.floor((size.height + GAP) / rows) - GAP);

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
          height: Math.max(MIN_HEIGHT, bounds.height + moveEvent.clientY - startY),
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

  return <main className="wall-canvas" ref={grid}>
    {sessions.map((session, index) => {
      const { id, target } = session;
      const bounds = layouts[id] ?? {
        left: (index % columns) * (width + GAP),
        top: Math.floor(index / columns) * (height + GAP),
        width,
        height,
      };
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
          }} />
        <div className="wall-resize" title="调整画面尺寸" onPointerDown={event => beginResize(event, id, bounds)} />
      </section>;
    })}
  </main>;
}

export { PENDING_TARGET_KEY };
