import React, { useEffect, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { IconClock, IconMonitor } from "./Icons";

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
    <div className="popup-shell" role="alertdialog" aria-labelledby="request-title" aria-describedby="request-details" onContextMenu={(e) => e.preventDefault()}>
      <div className="popup-top" data-tauri-drag-region>
        <span className="titlebar-mark" data-tauri-drag-region>R</span>
        <span id="request-title" data-tauri-drag-region>RemoteDesk · 远程控制申请</span>
        <span className="popup-countdown">
          <IconClock />
          {secondsLeft} 秒后拒绝
        </span>
      </div>

      <div className="control-peer" id="request-details">
        <span className="control-peer-icon"><IconMonitor size={22} /></span>
        <div className="control-peer-info">
          <div className="popup-peer-heading">
            <bdi className="control-peer-name" title={requesterName}>{requesterName}</bdi>
            <span className="popup-source">{source}</span>
          </div>
          <div>申请查看你的屏幕并操作鼠标和键盘</div>
        </div>
      </div>

      <div className="popup-footer">
        <button
          className="desk-btn desk-btn-subtle"
          disabled={submitting}
          onClick={() => respond(false)}
        >
          拒绝
        </button>
        <button
          className="desk-btn desk-btn-primary"
          disabled={submitting}
          onClick={() => respond(true)}
        >
          允许控制
        </button>
      </div>

      <div className="popup-bar-track">
        <div className="popup-bar-fill" style={{ width: `${progress}%` }} />
      </div>
    </div>
  );
};
