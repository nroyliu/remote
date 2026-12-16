use base64::{engine::general_purpose::STANDARD as B64, Engine};
use rustls::{pki_types::ServerName, ClientConfig, RootCertStore};
use serde::{Deserialize, Serialize};
use std::{sync::Arc, time::Duration};
use tokio::{
    io::{AsyncBufReadExt, AsyncRead, AsyncWrite, AsyncWriteExt, BufReader},
    net::TcpStream,
    time::timeout,
};
use tokio_rustls::TlsConnector;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SmtpConfig {
    pub host: String,
    pub port: u16,
    /// "ssl" (465), "starttls" (587), or "plain" (25)
    pub tls_mode: String,
    pub username: String,
    pub password: String,
    pub from_email: String,
    pub from_name: String,
}

impl Default for SmtpConfig {
    fn default() -> Self {
        Self {
            host: String::new(),
            port: 465,
            tls_mode: "ssl".to_string(),
            username: String::new(),
            password: String::new(),
            from_email: String::new(),
            from_name: "RemoteDesk".to_string(),
        }
    }
}

impl SmtpConfig {
    pub fn is_configured(&self) -> bool {
        !self.host.trim().is_empty()
            && self.port > 0
            && !self.username.trim().is_empty()
            && !self.password.trim().is_empty()
    }

    pub fn effective_from_email(&self) -> &str {
        if self.from_email.trim().is_empty() {
            self.username.trim()
        } else {
            self.from_email.trim()
        }
    }
}

fn build_tls_connector() -> Result<TlsConnector, String> {
    let mut roots = RootCertStore::empty();
    roots.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    let provider = Arc::new(rustls_rustcrypto::provider());
    let cfg = ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .map_err(|e| format!("TLS 协议初始化失败: {e}"))?
        .with_root_certificates(roots)
        .with_no_client_auth();
    Ok(TlsConnector::from(Arc::new(cfg)))
}

async fn read_smtp_response<R: AsyncRead + Unpin>(
    reader: &mut BufReader<R>,
) -> Result<(u16, String), String> {
    let mut full = String::new();
    let mut code = 0u16;
    loop {
        let mut line = String::new();
        let n = timeout(Duration::from_secs(15), reader.read_line(&mut line))
            .await
            .map_err(|_| "等待 SMTP 服务器响应超时".to_string())?
            .map_err(|e| format!("读取 SMTP 响应失败: {e}"))?;
        if n == 0 {
            return Err("SMTP 连接被服务端提前关闭".into());
        }
        let trimmed = line.trim_end_matches(['\r', '\n']);
        if trimmed.len() >= 3 {
            if let Ok(c) = trimmed[..3].parse::<u16>() {
                code = c;
            }
        }
        if !full.is_empty() {
            full.push('\n');
        }
        full.push_str(trimmed);
        // Multi-line response continues when 4th char is '-'
        if trimmed.len() < 4 || trimmed.as_bytes()[3] != b'-' {
            break;
        }
    }
    Ok((code, full))
}

async fn smtp_cmd<S: AsyncRead + AsyncWrite + Unpin>(
    stream: &mut BufReader<S>,
    cmd: &str,
    expected_codes: &[u16],
) -> Result<String, String> {
    timeout(Duration::from_secs(15), async {
        stream
            .get_mut()
            .write_all(format!("{cmd}\r\n").as_bytes())
            .await?;
        stream.get_mut().flush().await
    })
    .await
    .map_err(|_| "发送 SMTP 指令超时".to_string())?
    .map_err(|e| format!("发送 SMTP 指令失败: {e}"))?;

    let (code, resp) = read_smtp_response(stream).await?;
    if !expected_codes.contains(&code) {
        return Err(format!("SMTP 错误 ({code}): {resp}"));
    }
    Ok(resp)
}

async fn run_smtp_session<S: AsyncRead + AsyncWrite + Unpin>(
    mut stream: BufReader<S>,
    cfg: &SmtpConfig,
    to_email: &str,
    subject: &str,
    html_body: &str,
    already_greeted: bool,
) -> Result<(), String> {
    if !already_greeted {
        let (code, resp) = read_smtp_response(&mut stream).await?;
        if code != 220 {
            return Err(format!("SMTP 握手失败 ({code}): {resp}"));
        }
    }

    smtp_cmd(&mut stream, "EHLO remotedesk.local", &[250]).await?;

    // Authenticate with AUTH LOGIN (best compatibility across QQ/163/Aliyun/Gmail/Outlook)
    if !cfg.username.trim().is_empty() {
        let auth_res = smtp_cmd(&mut stream, "AUTH LOGIN", &[334]).await;
        if auth_res.is_ok() {
            smtp_cmd(&mut stream, &B64.encode(cfg.username.trim()), &[334]).await?;
            smtp_cmd(&mut stream, &B64.encode(cfg.password.trim()), &[235]).await?;
        } else {
            let plain = format!("\0{}\0{}", cfg.username.trim(), cfg.password.trim());
            smtp_cmd(&mut stream, &format!("AUTH PLAIN {}", B64.encode(plain)), &[235]).await?;
        }
    }

    let from_addr = cfg.effective_from_email();
    smtp_cmd(&mut stream, &format!("MAIL FROM:<{from_addr}>"), &[250]).await?;
    smtp_cmd(&mut stream, &format!("RCPT TO:<{}>", to_email.trim()), &[250, 251]).await?;
    smtp_cmd(&mut stream, "DATA", &[354]).await?;

    let from_name = if cfg.from_name.trim().is_empty() {
        "RemoteDesk"
    } else {
        cfg.from_name.trim()
    };
    let encoded_from_name = format!("=?UTF-8?B?{}?=", B64.encode(from_name));
    let encoded_subject = format!("=?UTF-8?B?{}?=", B64.encode(subject));
    let encoded_body = B64.encode(html_body);

    let message = format!(
        "From: {encoded_from_name} <{from_addr}>\r\n\
         To: <{}>\r\n\
         Subject: {encoded_subject}\r\n\
         MIME-Version: 1.0\r\n\
         Content-Type: text/html; charset=UTF-8\r\n\
         Content-Transfer-Encoding: base64\r\n\
         \r\n\
         {encoded_body}\r\n\
         .\r\n",
        to_email.trim()
    );

    timeout(Duration::from_secs(15), async {
        stream.get_mut().write_all(message.as_bytes()).await?;
        stream.get_mut().flush().await
    })
    .await
    .map_err(|_| "发送邮件正文超时".to_string())?
    .map_err(|e| format!("发送邮件正文失败: {e}"))?;

    let (code, resp) = read_smtp_response(&mut stream).await?;
    if code != 250 {
        return Err(format!("邮件投递被拒绝 ({code}): {resp}"));
    }

    let _ = smtp_cmd(&mut stream, "QUIT", &[221, 250]).await;
    Ok(())
}

pub async fn send_email(
    cfg: &SmtpConfig,
    to_email: &str,
    subject: &str,
    html_body: &str,
) -> Result<(), String> {
    if !cfg.is_configured() {
        return Err("服务端尚未配置 SMTP 邮箱，请先在 Web 后台配置发件邮箱".into());
    }
    let host = cfg.host.trim();
    let addr = format!("{host}:{}", cfg.port);
    let tcp = timeout(Duration::from_secs(12), TcpStream::connect(&addr))
        .await
        .map_err(|_| format!("连接 SMTP 服务器 {addr} 超时"))?
        .map_err(|e| format!("无法连接 SMTP 服务器 {addr}: {e}"))?;

    let mode = cfg.tls_mode.trim().to_lowercase();
    match mode.as_str() {
        "ssl" | "smtps" | "tls" => {
            let connector = build_tls_connector()?;
            let server_name = ServerName::try_from(host.to_string())
                .map_err(|_| format!("无效的 SMTP 域名/主机名: {host}"))?;
            let tls_stream = timeout(Duration::from_secs(12), connector.connect(server_name, tcp))
                .await
                .map_err(|_| "SMTP TLS 握手超时".to_string())?
                .map_err(|e| format!("SMTP TLS 握手失败: {e}"))?;
            run_smtp_session(BufReader::new(tls_stream), cfg, to_email, subject, html_body, false)
                .await
        }
        "starttls" => {
            let mut plain = BufReader::new(tcp);
            let (code, resp) = read_smtp_response(&mut plain).await?;
            if code != 220 {
                return Err(format!("SMTP 握手失败 ({code}): {resp}"));
            }
            smtp_cmd(&mut plain, "EHLO remotedesk.local", &[250]).await?;
            smtp_cmd(&mut plain, "STARTTLS", &[220]).await?;
            let raw_tcp = plain.into_inner();
            let connector = build_tls_connector()?;
            let server_name = ServerName::try_from(host.to_string())
                .map_err(|_| format!("无效的 SMTP 域名/主机名: {host}"))?;
            let tls_stream =
                timeout(Duration::from_secs(12), connector.connect(server_name, raw_tcp))
                    .await
                    .map_err(|_| "STARTTLS 握手超时".to_string())?
                    .map_err(|e| format!("STARTTLS 握手失败: {e}"))?;
            run_smtp_session(BufReader::new(tls_stream), cfg, to_email, subject, html_body, true)
                .await
        }
        _ => {
            run_smtp_session(BufReader::new(tcp), cfg, to_email, subject, html_body, false).await
        }
    }
}

pub fn build_verification_email_html(code: &str) -> String {
    format!(
        r#"<!DOCTYPE html>
<html>
<body style="margin:0;padding:24px;background:#0b1220;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI','PingFang SC','Microsoft YaHei',sans-serif;color:#ffffff;">
  <div style="max-width:460px;margin:0 auto;background:#132038;border:1px solid rgba(148,184,255,0.22);border-radius:14px;padding:28px;">
    <div style="display:inline-block;background:#2563eb;color:#ffffff;font-weight:700;font-size:14px;padding:6px 12px;border-radius:8px;letter-spacing:0.5px;">RD · RemoteDesk</div>
    <h2 style="margin:18px 0 8px;font-size:20px;color:#ffffff;">邮箱注册验证码</h2>
    <p style="margin:0 0 18px;font-size:13.5px;color:#b4c6e7;line-height:1.6;">你正在注册 RemoteDesk 账号，请在 10 分钟内输入以下 6 位验证码完成注册：</p>
    <div style="background:#0b1220;border:1px solid rgba(59,130,246,0.45);border-radius:10px;padding:16px;text-align:center;font-size:30px;font-weight:700;letter-spacing:8px;color:#ffffff;font-family:Consolas,monospace;">{code}</div>
    <p style="margin:18px 0 0;font-size:12px;color:#6e86b0;">如果这不是你本人的操作，请忽略此邮件。</p>
  </div>
</body>
</html>"#
    )
}
