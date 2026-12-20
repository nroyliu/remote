import ReactDOM from "react-dom/client";
import { getCurrentWindow } from "@tauri-apps/api/window";
import App from "./App";
import { ApprovalPopup } from "./ApprovalPopup";
import { RemoteSessionView } from "./RemoteSessionView";
import "./styles.css";
import "./dashboard.css";

interface InjectedWindowPayload {
  popup?: "approval" | "session" | "wall";
  id?: string;
  name?: string;
  source?: string;
  mode?: "lan" | "relay";
  label?: string;
  wsUrl?: string;
  authMode?: "password" | "request";
  password?: string;
  requesterName?: string;
}

declare global {
  interface Window {
    __REMOTEDESK_WINDOW__?: InjectedWindowPayload;
  }
}

const injected = window.__REMOTEDESK_WINDOW__;
const params = new URLSearchParams(window.location.search);
const popupType = injected?.popup || params.get("popup");

function closeSelfWindow() {
  try {
    getCurrentWindow().close();
  } catch {
    window.close();
  }
}

ReactDOM.createRoot(document.getElementById("root")!).render(
  popupType === "approval" ? (
    <ApprovalPopup
      requestId={injected?.id || params.get("id") || ""}
      requesterName={injected?.name || params.get("name") || "未知设备"}
      source={injected?.source || params.get("source") || "远程连接"}
    />
  ) : popupType === "session" ? (
    <RemoteSessionView
      isStandaloneWindow
      target={{
        mode: (injected?.mode || params.get("mode")) === "relay" ? "relay" : "lan",
        label: injected?.label || params.get("label") || "远程设备",
        wsUrl: injected?.wsUrl || params.get("wsUrl") || "",
        authMode:
          (injected?.authMode || params.get("authMode")) === "request" ? "request" : "password",
        password: injected?.password || params.get("password") || "",
        requesterName: injected?.requesterName || params.get("requester") || "RemoteDesk",
      }}
      onClose={closeSelfWindow}
    />
  ) : (
    <App wallWindow={popupType === "wall"} />
  )
);
