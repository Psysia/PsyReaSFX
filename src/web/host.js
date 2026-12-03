// One asynchronous protocol is shared by the ReaWebAPI and WebView2 transports.
const urgentMethods = new Set([
  "preview.stop", "preview.toggle", "tasks.cancel", "drag.cancel",
]);
const dialogMethods = new Set([
  "path.choose", "library.add", "library.drop", "management.action",
  "transfer.directory", "records.action", "asset.action", "drag.prepareFile",
]);
function expiredCatalog() {
  return new DOMException("Catalog view expired", "AbortError");
}

export class HostConnection extends EventTarget {
  constructor(send) {
    super();
    this.send = send;
    this.pending = new Map();
    this.prefix = Array.from(
      crypto.getRandomValues(new Uint32Array(3)),
      (value) => value.toString(16),
    ).join("-");
    this.sequence = 0;
    this.state = null;
    this.session = null;
    this.catalog = null;
    this.closed = false;
  }

  acceptCatalog(data) {
    const id = data?.catalogScope?.id;
    const epoch = data?.catalogEpoch;
    if (!id || !Number.isSafeInteger(epoch) || epoch < 0) return !this.catalog;
    if (this.catalog?.epoch === epoch) return this.catalog.id === id;
    if (this.catalog && this.catalog.epoch > epoch) return false;
    this.catalog = Object.freeze({ id, epoch });
    for (const [key, request] of this.pending) {
      if (request.method === "session.ready") continue;
      this.pending.delete(key);
      clearTimeout(request.timer);
      request.reject(expiredCatalog());
    }
    return true;
  }

  // A workspace keeps this binding for its entire lifetime, including delayed
  // commands from modal dialogs, drag preparation and native filesystem reads.
  bindCatalog() {
    const binding = this.catalog;
    const guard = () => {
      if (this.closed || this.catalog !== binding) throw expiredCatalog();
    };
    const invoke = async (method, ...args) => {
      guard();
      const result = await this[method](...args);
      if (method === "artworkUrl" && typeof result === "string" && result.startsWith("blob:")
          && (this.closed || this.catalog !== binding))
        URL.revokeObjectURL(result);
      guard();
      return result;
    };
    const view = {
      session: this.session, runtime: this.runtime,
      request: (method, params) => this.request(method, params, binding),
    };
    for (const method of ["keyboardState", "dragFiles", "sourceLocation", "reveal", "artworkUrl"])
      if (this[method]) view[method] = (...args) => invoke(method, ...args);
    return view;
  }

  receive(raw) {
    if (this.closed) return;
    let message;
    try {
      message = typeof raw === "string" ? JSON.parse(raw) : raw;
    } catch {
      return;
    }
    if (!message || typeof message !== "object" || Array.isArray(message) || message.protocol !== 1) return;
    if (message.event === "state") {
      if (!message.data || typeof message.data !== "object" || Array.isArray(message.data)) return;
      if (!this.acceptCatalog(message.data)) return;
      if (this.session && this.catalog) {
        this.session = { ...this.session, catalogScope: message.data.catalogScope,
          catalogTabs: message.data.catalogTabs, catalogEpoch: this.catalog.epoch };
      }
      this.state = message.data;
      this.dispatchEvent(new CustomEvent("state", { detail: message.data }));
      return;
    }
    if (typeof message.id !== "string" || typeof message.ok !== "boolean") return;
    const request = this.pending.get(message.id);
    if (!request) return;
    clearTimeout(request.timer);
    this.pending.delete(message.id);
    if (message.ok && request.method === "session.ready") {
      const current = this.state;
      const accepted = this.acceptCatalog(message.result);
      if (accepted && current && this.catalog && current.catalogEpoch !== this.catalog.epoch)
        this.state = null;
      request.resolve(!accepted && current && this.catalog
        ? { ...message.result, catalogScope: current.catalogScope, catalogTabs: current.catalogTabs, catalogEpoch: this.catalog.epoch }
        : message.result);
    } else if (message.ok) request.resolve(message.result);
    else request.reject(new Error(message.error || "宿主操作失败"));
  }

  request(method, params = {}, binding = this.catalog) {
    if (this.closed) return Promise.reject(new Error("宿主连接已关闭"));
    if (binding !== this.catalog) return Promise.reject(expiredCatalog());
    // Reserve four slots for stopping audio and cancelling work when reads stall.
    if (this.pending.size >= (urgentMethods.has(method) ? 32 : 28))
      return Promise.reject(new Error("操作正在排队，请稍后重试"));
    const id = `${this.prefix}-${++this.sequence}`;
    let message;
    try {
      if (typeof method !== "string" || !params || typeof params !== "object" || Array.isArray(params))
        throw new Error("无效宿主请求");
      // Capture the caller's values now; later input events may mutate its draft.
      const envelope = { protocol: 1, id, method, params };
      if (binding && method !== "session.ready") {
        envelope.catalogId = binding.id;
        envelope.catalogEpoch = binding.epoch;
      }
      const encoded = JSON.stringify(envelope);
      if (new TextEncoder().encode(encoded).length > 900000)
        throw new Error("请求过大，请缩小操作范围");
      // Native ReaWebAPI rejects undefined properties, including optional fields.
      message = JSON.parse(encoded);
    } catch (error) {
      return Promise.reject(error);
    }
    return new Promise((resolve, reject) => {
      const timer = setTimeout(
        () => {
          this.pending.delete(id);
          reject(new Error("宿主响应超时，请检查 REAPER 是否正在处理模态窗口"));
        },
        dialogMethods.has(method)
          ? 300000
          : 25000,
      );
      this.pending.set(id, { method, resolve, reject, timer });
      Promise.resolve()
        .then(() => {
          if (this.closed || !this.pending.has(id)) return;
          return this.send(message);
        })
        .catch((error) => {
          clearTimeout(timer);
          this.pending.delete(id);
          reject(error);
        });
    });
  }

  close() {
    if (this.closed) return;
    this.closed = true;
    for (const request of this.pending.values()) {
      clearTimeout(request.timer);
      request.reject(new Error("窗口已关闭"));
    }
    this.pending.clear();
    this.dispose?.();
  }
}

function inspectRuntime(native, policy) {
  if (
    !policy ||
    native?.protocol !== policy.protocol ||
    !policy.runtime_contracts?.includes(native?.runtime?.contract) ||
    !policy.web_contracts?.includes(native?.webRuntime?.contract) ||
    !(native?.runtime?.host?.maxMessageBytes >= policy.minimum_message_bytes)
  ) {
    throw new Error(
      "ReaWebAPI 接口契约不兼容。请关闭 REAPER，使用安装器的 -UseBundledRuntime 选项恢复随包版本，再重启。",
    );
  }
  const version = typeof native.version === "string" ? native.version : "未知";
  const baseline = policy.baseline_versions?.includes(version);
  const dockWarning =
    !baseline && /^0\.3\.9\.(29|30|31|32)(?:-prs\.1)?$/.test(version);
  return {
    version,
    status: dockWarning
      ? "dock_patch_required"
      : baseline
        ? policy.validation_status
        : "external_unverified",
    notice: dockWarning
      ? "此运行时缺少停靠／浮动切换修复。请在 ReaPack 更新 PsyReaSFX WebView Runtime 至 0.3.9.30，并完全重启 REAPER。"
      : baseline
        ? policy.validation_status === "native_acceptance_pending"
          ? policy.distribution_channel === "stable"
            ? "稳定发行基线 · 实机验收记录待补充"
            : "随包候选版本 · 待 REAPER 实机验收"
          : "随包基线版本"
        : "外部版本 · 接口检查通过，尚未完成本应用回归验证",
  };
}

export async function connectHost() {
  let connection;
  let native;
  if (window.reaper?.lifecycle?.ready) {
    native = await window.reaper.lifecycle.ready;
    if (native?.protocol !== 1) {
      throw new Error("ReaWebAPI 协议版本不兼容，请恢复随包运行时版本。");
    }
    if (
      typeof window.reaper.host?.send !== "function" ||
      typeof window.reaper.events?.on !== "function"
    ) {
      throw new Error("ReaWebAPI 缺少消息通道，请使用完整安装包恢复随包版本。");
    }
    connection = new HostConnection((message) =>
      window.reaper.host.send(message),
    );
    connection.dispose = await window.reaper.events.on("message", (raw) =>
      connection.receive(raw),
    );
    // A reused/native window may retain routing from its previous document.
    // Configure the window itself; app.json and DOM preventDefault alone do
    // not disable the runtime's document-start Main/Space forwarding handlers.
    try {
      const keyboard = window.reaper.window;
      for (const [method, value] of [
        ["setDawKeyboard", false],
        ["setShortcutRouting", false],
        ["setKeyboardCapture", true],
      ]) {
        if (typeof keyboard?.[method] !== "function")
          throw new Error(
            "当前 ReaWebAPI 缺少窗口键盘控制，请更新随包运行时。",
          );
        await keyboard[method](value);
      }
      connection.keyboardState = () => keyboard.getState();
      const state = await connection.keyboardState();
      if (
        state.dawKeyboard !== false ||
        state.shortcutRouting !== false ||
        state.keyboardCapture !== true
      )
        throw new Error(
          "窗口未能启用本地试听键盘控制，请关闭此窗口后重新打开。",
        );
    } catch (error) {
      connection.close();
      throw error;
    }
    connection.subscribeDrops = async (callback) => {
      const dispose = await window.reaper.events.on("native-drop", callback);
      if (connection.closed) {
        dispose();
        return;
      }
      const previousDispose = connection.dispose;
      connection.dispose = () => {
        previousDispose?.();
        dispose();
      };
    };
    connection.dragFiles = (paths) => {
      if (!window.reaper.dragDrop?.startFiles)
        return Promise.reject(
          new Error("当前 ReaWebAPI 未提供原生文件拖放，请更新扩展。"),
        );
      return window.reaper.dragDrop.startFiles(paths);
    };
    connection.sourceLocation = async (path, allowOriginal = false) => {
      if (connection.session.catalogScope?.kind !== "soundminer") return path;
      const result = await connection.request("soundminer.sourceLocation", { path, allowOriginal });
      return result.path;
    };
    connection.reveal = async (path) => {
      if (!window.reaper.system?.revealInFileManager)
        return Promise.reject(new Error("当前扩展不支持打开文件位置"));
      const binding = connection.catalog;
      const resolved = await connection.sourceLocation(path);
      if (binding !== connection.catalog || connection.closed) throw expiredCatalog();
      return window.reaper.system.revealInFileManager(resolved);
    };
    connection.artworkUrl = async (path) => {
      if (!window.reaper.fs?.stat || !window.reaper.fs?.readFile) return null;
      // Native fs readers may retain restrictive handles. Only give them a
      // closed PRS copy; the original is read by the shared source adapter.
      let prepared;
      const binding = connection.catalog;
      const deadline = Date.now() + 25000;
      do {
        if (connection.closed || binding !== connection.catalog) return null;
        prepared = await connection.request("artwork.prepare", { path }, binding);
        if (!prepared?.pending) break;
        await new Promise((resolve) => setTimeout(resolve, 100));
      } while (Date.now() < deadline);
      if (connection.closed || binding !== connection.catalog || !prepared?.path) return null;
      const privatePath = prepared.path;
      const info = await window.reaper.fs.stat(privatePath);
      if (connection.closed || binding !== connection.catalog || !info.exists || !info.size || info.size > 2 * 1024 * 1024)
        return null;
      const bytes = await window.reaper.fs.readFile(privatePath, {
        encoding: "binary",
      });
      const extension = path.split(".").pop().toLowerCase();
      const mime = {
        png: "image/png",
        jpg: "image/jpeg",
        jpeg: "image/jpeg",
        webp: "image/webp",
        gif: "image/gif",
        bmp: "image/bmp",
      }[extension];
      if (!mime || connection.closed || binding !== connection.catalog) return null;
      return URL.createObjectURL(new Blob([bytes], { type: mime }));
    };
  } else if (window.chrome?.webview) {
    const webview = window.chrome.webview;
    connection = new HostConnection((message) => webview.postMessage(message));
    const receive = (event) => connection.receive(event.data);
    webview.addEventListener("message", receive);
    connection.dispose = () => webview.removeEventListener("message", receive);
    connection.dragFiles = (paths) =>
      connection.request("drag.files", { paths });
    connection.reveal = (path) => connection.request("system.reveal", { path });
    connection.artworkUrl = (path) =>
      connection.request("artwork.url", { path });
  } else {
    throw new Error(
      "请在 REAPER 动作列表中运行打包后的 PsyReaSFX.lua，或通过 Windows Desktop 宿主打开此界面。",
    );
  }
  try {
    connection.session = await connection.request("session.ready");
    if (connection.session.protocol !== 1) {
      throw new Error("宿主协议版本不匹配，请重新构建前端与 Lua 后端。");
    }
    if (native) {
      connection.runtime = inspectRuntime(
        native,
        connection.session.runtimePolicy,
      );
      if (connection.session.sourceProtection && !connection.session.capabilities?.sharedSourceReads) {
        connection.runtime.status = "shared_read_required";
        connection.runtime.notice = "原音频保护需要新版共享只读接口。请安装 0.9.4 Beta 1 随包运行库并完全重启 REAPER；已有库仍可浏览。";
      }
    }
    return connection;
  } catch (error) {
    connection.close();
    throw error;
  }
}
