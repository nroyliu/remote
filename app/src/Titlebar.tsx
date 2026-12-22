import React from "react";
import { getCurrentWindow } from "@tauri-apps/api/window";

interface Props {
  subtitle?: string;
  children?: React.ReactNode;
}

function WindowControls() {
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

  return (
    <div className="titlebar-controls">
      <button className="win-btn" onClick={handleMinimize} title="最小化" aria-label="最小化">
        <svg width="10" height="10" viewBox="0 0 10 10">
          <path d="M0 5.5h10" stroke="currentColor" strokeWidth="1.2" />
        </svg>
      </button>
      <button className="win-btn" onClick={handleToggleMax} title="最大化 / 还原" aria-label="最大化 / 还原">
        <svg width="10" height="10" viewBox="0 0 10 10">
          <rect x="0.5" y="0.5" width="9" height="9" fill="none" stroke="currentColor" strokeWidth="1.1" />
        </svg>
      </button>
      <button className="win-btn win-btn-close" onClick={handleClose} title="关闭" aria-label="关闭">
        <svg width="10" height="10" viewBox="0 0 10 10">
          <path d="M1 1l8 8M9 1L1 9" stroke="currentColor" strokeWidth="1.2" />
        </svg>
      </button>
    </div>
  );
}

export const Titlebar: React.FC<Props> = ({ subtitle, children }) => {
  return (
    <div className="titlebar" data-tauri-drag-region>
      <div className="titlebar-left" data-tauri-drag-region>
        {!subtitle && <span className="titlebar-mark" data-tauri-drag-region>R</span>}
        <span className="titlebar-name" data-tauri-drag-region>
          {subtitle || "RemoteDesk"}
        </span>
      </div>
      {children}
      <WindowControls />
    </div>
  );
};
