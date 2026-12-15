import React, { useEffect, useState } from "react";
import { invoke } from "@tauri-apps/api/core";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { IconMonitor } from "./Icons";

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
    <div className="popup-root" onContextMenu={(e) => e.preventDefault()}>
      <div className="popup-header" data-tauri-drag-region>
        <div className="popup-title-row" data-tauri-drag-region>
          <span className="popup-icon">
            <IconMonitor size={14} />
          </span>
          <span className="popup-title" data-tauri-drag-region>
            远程控制申请
          </span>
          <span className="popup-source">{source}</span>
        </div>
        <span className="popup-timer mono">{secondsLeft}s</span>
      </div>

      <div className="popup-body">
        <div className="popup-requester">
          <strong>{requesterName}</strong> 正在申请远程控制此电脑
        </div>
        <div className="popup-hint">同意后对方将可以查看屏幕并操作鼠标键盘</div>
      </div>

      <div className="popup-actions">
        <button
          className="desk-btn desk-btn-subtle popup-btn"
          disabled={submitting}
          onClick={() => respond(false)}
        >
          拒绝
        </button>
        <button
          className="desk-btn desk-btn-approve popup-btn"
          disabled={submitting}
          onClick={() => respond(true)}
        >
          同意控制
        </button>
      </div>

      <div className="popup-progress-track">
        <div className="popup-progress-bar" style={{ width: `${progress}%` }} />
      </div>
    </div>
  );
};
