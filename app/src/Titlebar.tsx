import React from "react";
import { getCurrentWindow } from "@tauri-apps/api/window";

interface Props {
  subtitle?: string;
}

export function WindowControls({ sidebar = false }: { sidebar?: boolean }) {
  const handleMinimize = () => {
    try {
      getCurrentWindow().minimize();
    } catch {
      // browser preview fallback
    }
  };

  const handleToggleMax = () => {
    try {
      getCurrentWindow().toggleMaximize();
    } catch {
      // browser preview fallback
    }
  };

  const handleClose = () => {
    try {
      getCurrentWindow().close();
    } catch {
      // browser preview fallback
    }
  };

  if (sidebar) {
    return (
      <div className="window-lights" data-tauri-drag-region>
        <button onClick={handleClose} title="关闭" aria-label="关闭">×</button>
        <button onClick={handleMinimize} title="最小化" aria-label="最小化">−</button>
        <button onClick={handleToggleMax} title="最大化 / 还原" aria-label="最大化 / 还原">+</button>
      </div>
    );
  }

  return (
    <div className="titlebar-controls">
      <button className="win-btn" onClick={handleMinimize} title="最小化" aria-label="最小化">
        <svg width="10" height="10" viewBox="0 0 10 10">
          <path d="M1 5h8" stroke="currentColor" strokeWidth="1.2" />
        </svg>
      </button>
      <button className="win-btn" onClick={handleToggleMax} title="最大化 / 还原" aria-label="最大化">
        <svg width="10" height="10" viewBox="0 0 10 10">
          <rect x="1.5" y="1.5" width="7" height="7" fill="none" stroke="currentColor" strokeWidth="1.1" />
        </svg>
      </button>
      <button className="win-btn win-btn-close" onClick={handleClose} title="关闭" aria-label="关闭">
        <svg width="10" height="10" viewBox="0 0 10 10">
          <path d="M2 2l6 6M8 2L2 8" stroke="currentColor" strokeWidth="1.2" />
        </svg>
      </button>
    </div>
  );
}

export const Titlebar: React.FC<Props> = ({ subtitle }) => {
  return (
    <div className="titlebar" data-tauri-drag-region>
      <div className="titlebar-left" data-tauri-drag-region>
        <span className="titlebar-mark">R</span>
        <span className="titlebar-name" data-tauri-drag-region>
          RemoteDesk
        </span>
        {subtitle && (
          <span className="titlebar-sub" data-tauri-drag-region>
            / {subtitle}
          </span>
        )}
      </div>

      <WindowControls />
    </div>
  );
};
