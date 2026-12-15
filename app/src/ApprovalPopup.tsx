import React, { useEffect, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { IconMonitor, IconShield } from "./Icons";

interface Props {
  requestId: string;
  requesterName: string;
  source: string;
}

export const ApprovalPopup: React.FC<Props> = ({ requestId, requesterName, source }) => {
  const [secondsLeft, setSecondsLeft] = useState(30);
  const [submitting, setSubmitting] = useState(false);

  const respond = async (approved: boolean) => {
    if (submitting) return;
    setSubmitting(true);
    try {
      await invoke("respond_control_request", { requestId, approved });
    } catch {
      try {
        await getCurrentWindow().close();
      } catch {
        // ignore
      }
    }
  };

  useEffect(() => {
    const timer = window.setInterval(() => {
      setSecondsLeft((prev) => {
        if (prev <= 1) {
          window.clearInterval(timer);
          void respond(false);
          return 0;
        }
        return prev - 1;
      });
    }, 1000);
    return () => window.clearInterval(timer);
  }, []);

  const progress = Math.max(0, (secondsLeft / 30) * 100);

  return (
    <div className="popup-shell" onContextMenu={(e) => e.preventDefault()}>
      <div className="popup-top" data-tauri-drag-region>
        <div className="popup-brand" data-tauri-drag-region>
          <span className="popup-pulse" />
          <span className="popup-kicker" data-tauri-drag-region>
            RemoteDesk · 授权请求
          </span>
        </div>
        <div className="popup-badges">
          <span className="popup-pill">{source}</span>
          <span className="popup-countdown mono">{secondsLeft}s</span>
        </div>
      </div>

      <div className="popup-peer-card">
        <div className="popup-avatar">
          <IconMonitor size={20} />
        </div>
        <div className="popup-peer-info">
          <div className="popup-peer-name">{requesterName}</div>
          <div className="popup-peer-sub">
            <IconShield size={12} />
            <span>请求查看桌面并接管鼠标与键盘</span>
          </div>
        </div>
      </div>

      <div className="popup-footer">
        <button
          className="popup-btn popup-btn-reject"
          disabled={submitting}
          onClick={() => respond(false)}
        >
          拒绝
        </button>
        <button
          className="popup-btn popup-btn-accept"
          disabled={submitting}
          onClick={() => respond(true)}
        >
          同意控制
        </button>
      </div>

      <div className="popup-bar-track">
        <div className="popup-bar-fill" style={{ width: `${progress}%` }} />
      </div>
    </div>
  );
};
