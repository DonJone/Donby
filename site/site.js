(() => {
  const root = document.documentElement;
  const isZh = (root.lang || "").toLowerCase().startsWith("zh");
  const reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)").matches;

  // Clipboard helper with legacy fallback for Safari / WebView / non-HTTPS contexts
  const copyText = async (text) => {
    if (!text) return false;
    if (navigator.clipboard && typeof navigator.clipboard.writeText === "function" && window.isSecureContext) {
      try {
        await navigator.clipboard.writeText(text);
        return true;
      } catch {
        // Fall through to legacy textarea copy
      }
    }
    try {
      const area = document.createElement("textarea");
      area.value = text;
      area.setAttribute("readonly", "");
      area.style.position = "fixed";
      area.style.top = "-9999px";
      area.style.left = "-9999px";
      area.style.opacity = "0";
      document.body.appendChild(area);
      area.focus();
      area.select();
      area.setSelectionRange(0, text.length);
      const ok = document.execCommand("copy");
      document.body.removeChild(area);
      return ok;
    } catch {
      return false;
    }
  };

  // Detect OS, form factor, browser engine, in-app WebView, and macOS CPU architecture
  const detectClientEnv = () => {
    const params = new URLSearchParams(window.location.search);
    const preview = (params.get("ua_preview") || "").toLowerCase().trim();
    if (preview) {
      const presets = {
        "macos-arm64": { os: "macos", device: "desktop", browser: "safari", webview: "none", arch: "arm64" },
        "macos-x64": { os: "macos", device: "desktop", browser: "chrome", webview: "none", arch: "x86_64" },
        windows: { os: "windows", device: "desktop", browser: "edge", webview: "none", arch: "unknown" },
        linux: { os: "linux", device: "desktop", browser: "firefox", webview: "none", arch: "unknown" },
        ios: { os: "ios", device: "mobile", browser: "safari", webview: "none", arch: "unknown" },
        ipados: { os: "ipados", device: "tablet", browser: "safari", webview: "none", arch: "unknown" },
        android: { os: "android", device: "mobile", browser: "chrome", webview: "none", arch: "unknown" },
        wechat: { os: "ios", device: "mobile", browser: "safari", webview: "wechat", arch: "unknown" },
      };
      if (presets[preview]) {
        return { ...presets[preview], isPreview: true };
      }
    }

    const ua = navigator.userAgent || "";
    const uaData = navigator.userAgentData;
    const platform = (uaData && uaData.platform) || navigator.platform || "";
    const maxTouch = navigator.maxTouchPoints || 0;

    let webview = "none";
    if (/MicroMessenger/i.test(ua)) {
      webview = "wechat";
    } else if (/\bQQ\/|\bMQQBrowser\/.*QQ\b|\bQQTheme\b/i.test(ua)) {
      webview = "qq";
    } else if (/Weibo|DingTalk|Lark|Feishu|BytedanceWebview|Aweme|FBAN|FBAV|Instagram|Line\/|Twitter|xhs/i.test(ua)) {
      webview = "inapp";
    } else if (/\bwv\b/i.test(ua) && /Android/i.test(ua)) {
      webview = "inapp";
    }

    let os = "unknown";
    if (/iPhone|iPod/i.test(ua)) {
      os = "ios";
    } else if (/iPad/i.test(ua) || (/Macintosh|MacIntel/i.test(ua + " " + platform) && maxTouch > 1)) {
      os = "ipados";
    } else if (/Android/i.test(ua)) {
      os = "android";
    } else if (/Mac OS X|Macintosh|macOS|MacIntel/i.test(ua + " " + platform)) {
      os = "macos";
    } else if (/Windows|Win32|Win64|WOW64/i.test(ua + " " + platform)) {
      os = "windows";
    } else if (/Linux|CrOS|X11/i.test(ua + " " + platform)) {
      os = "linux";
    }

    let device = "desktop";
    if (os === "ios") {
      device = "mobile";
    } else if (os === "ipados") {
      device = "tablet";
    } else if (os === "android") {
      device = /Mobile/i.test(ua) || (uaData && uaData.mobile) ? "mobile" : "tablet";
    } else if (uaData && uaData.mobile) {
      device = "mobile";
    }

    let browser = "other";
    if (/Edg\//i.test(ua)) {
      browser = "edge";
    } else if (/Firefox\/|FxiOS/i.test(ua)) {
      browser = "firefox";
    } else if (/Chrome\/|CriOS/i.test(ua) && !/Edg\//i.test(ua)) {
      browser = "chrome";
    } else if (/Safari\//i.test(ua) && !/Chrome\/|CriOS|Android/i.test(ua)) {
      browser = "safari";
    }

    return { os, device, browser, webview, arch: "unknown", isPreview: false };
  };

  // Best-effort macOS architecture hint (never guesses when uncertain)
  const detectMacArch = async (env) => {
    if (env.os !== "macos") return "unknown";
    if (env.arch !== "unknown") return env.arch;

    if (navigator.userAgentData && typeof navigator.userAgentData.getHighEntropyValues === "function") {
      try {
        const hints = await navigator.userAgentData.getHighEntropyValues(["architecture"]);
        const raw = (hints && hints.architecture ? String(hints.architecture) : "").toLowerCase();
        if (raw.includes("arm")) return "arm64";
        if (raw.includes("x86")) return "x86_64";
      } catch {
        // Ignore permission/browser restriction
      }
    }

    try {
      const canvas = document.createElement("canvas");
      const gl = canvas.getContext("webgl") || canvas.getContext("experimental-webgl");
      if (gl) {
        const debugInfo = gl.getExtension("WEBGL_debug_renderer_info");
        if (debugInfo) {
          const renderer = String(gl.getParameter(debugInfo.UNMASKED_RENDERER_WEBGL) || "");
          if (/Apple\s+M\d|Apple\s+GPU/i.test(renderer)) return "arm64";
          if (/Intel|AMD\s+Radeon|NVIDIA/i.test(renderer)) return "x86_64";
        }
      }
    } catch {
      // Ignore WebGL unavailability
    }

    return "unknown";
  };

  const applyEnvAttributes = (env) => {
    root.dataset.os = env.os;
    root.dataset.device = env.device;
    root.dataset.browser = env.browser;
    root.dataset.webview = env.webview;
    root.dataset.arch = env.arch;
  };

  const getCopyDict = () =>
    isZh
      ? {
          copyLink: "复制网址",
          copiedLink: "已复制网址",
          shareToMac: "发送到 Mac",
          shareTitle: "Donby — macOS 原生 4K HDR 播放器",
          shareText: "在 Mac 上打开下载 Donby（macOS 13+）",
          close: "关闭",
          webviewWechat: "当前在微信内置浏览器中打开，文件下载或 GitHub 跳转可能受限。建议点击右上角在系统浏览器打开，或复制网址到 Mac。",
          webviewQQ: "当前在 QQ 内置浏览器中打开，文件下载或外部跳转可能受限。建议在系统浏览器打开，或复制网址到 Mac。",
          webviewGeneric: "当前在应用内置浏览器中打开，建议在系统浏览器或 Mac 端打开以获得完整下载体验。",
          mobileTitle: "MACOS 专属应用",
          mobileBody: "当前为移动设备。Donby 仅提供 macOS 13+ 原生安装包，请将网址发送到 Mac 打开下载。",
          tabletBody: "当前为 iPad / 平板设备。Donby 仅提供 macOS 13+ 原生安装包，请在 Mac 上打开下载。",
          windowsTitle: "当前系统：WINDOWS",
          linuxTitle: "当前系统：LINUX",
          desktopOtherBody: "Donby 为 macOS 13+ 原生客户端（Apple Silicon & Intel x64）。你可以在此浏览功能规格，或前往 GitHub 查看源码与 Releases。",
          macArmTag: "已识别：Apple Silicon (arm64)",
          macX64Tag: "已识别：Intel x64 (x86_64)",
          macArmHint: "已检测到当前设备为 Apple Silicon，下载时请选择 arm64 DMG 安装包。",
          macX64Hint: "已检测到当前设备为 Intel x64，下载时请选择 x86_64 DMG 安装包。",
          downloadMobileHint: "建议复制当前链接到 Mac 浏览器打开，直接获取对应芯片架构的 DMG 安装包。",
          menuOpen: "打开导航菜单",
          menuClose: "关闭导航菜单",
          changelogEmpty: "暂无发版记录，请前往 GitHub Releases 查看。",
          changelogError: "未能加载发版记录，请直接前往 GitHub Releases 查看。",
          changelogNoBody: "本次发版未附带额外提交说明。",
          changelogShowMore: (remaining) => `展开更多版本（剩余 ${remaining} 个）`,
          changelogReleaseLink: "GitHub Release",
          changelogCommitLink: (sha) => `Commit ${sha}`,
        }
      : {
          copyLink: "COPY LINK",
          copiedLink: "LINK COPIED",
          shareToMac: "SEND TO MAC",
          shareTitle: "Donby — Native macOS 4K HDR Player",
          shareText: "Open on your Mac to download Donby for macOS 13+.",
          close: "Dismiss",
          webviewWechat: "Opened inside WeChat. Downloads and GitHub links may be restricted — open in your system browser or copy the link to your Mac.",
          webviewQQ: "Opened inside QQ in-app browser. Open in your system browser or copy the link to your Mac.",
          webviewGeneric: "Opened inside an in-app browser. Open in your system browser or on a Mac for direct DMG downloads.",
          mobileTitle: "MACOS ONLY",
          mobileBody: "You are on a mobile device. Donby requires macOS 13+ — send or copy this link to your Mac to download.",
          tabletBody: "You are on a tablet. Donby requires macOS 13+ — open this link on your Mac to download.",
          windowsTitle: "WINDOWS DETECTED",
          linuxTitle: "LINUX DETECTED",
          desktopOtherBody: "Donby is a native macOS 13+ app (Apple Silicon & Intel x64). Browse specs here or inspect source and releases on GitHub.",
          macArmTag: "Detected: Apple Silicon (arm64)",
          macX64Tag: "Detected: Intel x64 (x86_64)",
          macArmHint: "Apple Silicon Mac detected. Choose the arm64 DMG package in GitHub Releases.",
          macX64Hint: "Intel x64 Mac detected. Choose the x86_64 DMG package in GitHub Releases.",
          downloadMobileHint: "Copy or share this page to your Mac to download the native DMG installer.",
          menuOpen: "Open navigation menu",
          menuClose: "Close navigation menu",
          changelogEmpty: "No tagged releases found. View releases on GitHub.",
          changelogError: "Unable to load release history. View releases on GitHub.",
          changelogNoBody: "No additional commit notes for this release.",
          changelogShowMore: (remaining) => `SHOW MORE RELEASES (${remaining} MORE)`,
          changelogReleaseLink: "GitHub Release",
          changelogCommitLink: (sha) => `Commit ${sha}`,
        };

  const getCanonicalUrl = () => {
    const canonical = document.querySelector('link[rel="canonical"]');
    if (canonical && canonical.href) return canonical.href;
    return window.location.origin + window.location.pathname;
  };

  const bindLinkActions = (container, dict) => {
    const url = getCanonicalUrl();
    const copyBtn = container.querySelector("[data-ua-copy-url]");
    if (copyBtn) {
      copyBtn.addEventListener("click", async () => {
        const ok = await copyText(url);
        if (!ok) return;
        copyBtn.textContent = dict.copiedLink;
        window.setTimeout(() => {
          copyBtn.textContent = dict.copyLink;
        }, 1800);
      });
    }

    const shareBtn = container.querySelector("[data-ua-share]");
    if (shareBtn) {
      if (typeof navigator.share === "function") {
        shareBtn.addEventListener("click", async () => {
          try {
            await navigator.share({
              title: dict.shareTitle,
              text: dict.shareText,
              url,
            });
          } catch {
            // User cancelled share sheet
          }
        });
      } else {
        shareBtn.remove();
      }
    }
  };

  const renderWebViewBar = (env, dict) => {
    if (env.webview === "none") return;
    if (document.querySelector(".ua-webview-bar")) return;

    const text =
      env.webview === "wechat"
        ? dict.webviewWechat
        : env.webview === "qq"
          ? dict.webviewQQ
          : dict.webviewGeneric;

    const bar = document.createElement("div");
    bar.className = "ua-webview-bar";
    bar.setAttribute("role", "status");
    bar.innerHTML = `
      <div class="ua-webview-inner">
        <p class="ua-webview-text"></p>
        <div class="ua-webview-actions">
          <button class="ua-action-btn" type="button" data-ua-copy-url></button>
          <button class="ua-dismiss-btn" type="button" aria-label="${dict.close}">&times;</button>
        </div>
      </div>
    `;
    bar.querySelector(".ua-webview-text").textContent = text;
    bar.querySelector("[data-ua-copy-url]").textContent = dict.copyLink;
    document.body.insertBefore(bar, document.body.firstChild);

    const syncBarHeight = () => {
      if (!bar.isConnected) {
        root.style.setProperty("--webview-bar-h", "0px");
        return;
      }
      const h = Math.ceil(bar.getBoundingClientRect().height);
      root.style.setProperty("--webview-bar-h", `${h}px`);
    };
    syncBarHeight();
    window.addEventListener("resize", syncBarHeight, { passive: true });
    window.addEventListener("load", syncBarHeight, { once: true });
    if (document.fonts && document.fonts.ready) {
      document.fonts.ready.then(syncBarHeight).catch(() => {});
    }
    if ("ResizeObserver" in window) {
      const ro = new ResizeObserver(syncBarHeight);
      ro.observe(bar);
    }

    bar.querySelector(".ua-dismiss-btn").addEventListener("click", () => {
      bar.remove();
      root.style.setProperty("--webview-bar-h", "0px");
    });

    bindLinkActions(bar, dict);
  };

  const renderClientNotices = (env, dict) => {
    const heroSlot = document.querySelector("[data-ua-hero-note]");
    const downloadSlot = document.querySelector("[data-ua-download-note]");
    const archSlot = document.querySelector("[data-ua-arch-badge]");

    // Reset previous arch highlights
    document.querySelectorAll("[data-arch-token]").forEach((el) => {
      el.classList.remove("is-recommended");
    });

    if (env.os === "macos") {
      if (env.arch === "arm64" || env.arch === "x86_64") {
        const tagText = env.arch === "arm64" ? dict.macArmTag : dict.macX64Tag;
        const hintText = env.arch === "arm64" ? dict.macArmHint : dict.macX64Hint;
        if (archSlot) {
          archSlot.textContent = tagText;
          archSlot.hidden = false;
        }
        if (downloadSlot) {
          downloadSlot.className = "ua-note ua-note-mac";
          downloadSlot.innerHTML = `<p class="ua-note-body"></p>`;
          downloadSlot.querySelector(".ua-note-body").textContent = hintText;
          downloadSlot.hidden = false;
        }
        document.querySelectorAll(`[data-arch-token="${env.arch}"]`).forEach((el) => {
          el.classList.add("is-recommended");
        });
      }
      return;
    }

    if (env.os === "ios" || env.os === "ipados" || env.os === "android") {
      const bodyText = env.device === "tablet" ? dict.tabletBody : dict.mobileBody;
      const canShare = typeof navigator.share === "function";
      if (heroSlot) {
        heroSlot.className = "ua-note";
        heroSlot.innerHTML = `
          <div class="ua-note-copy">
            <p class="ua-note-title"></p>
            <p class="ua-note-body"></p>
          </div>
          <div class="ua-note-actions">
            ${canShare ? '<button class="ua-action-btn ua-action-btn-primary" type="button" data-ua-share></button>' : ""}
            <button class="ua-action-btn" type="button" data-ua-copy-url></button>
          </div>
        `;
        heroSlot.querySelector(".ua-note-title").textContent = dict.mobileTitle;
        heroSlot.querySelector(".ua-note-body").textContent = bodyText;
        const shareBtn = heroSlot.querySelector("[data-ua-share]");
        if (shareBtn) shareBtn.textContent = dict.shareToMac;
        heroSlot.querySelector("[data-ua-copy-url]").textContent = dict.copyLink;
        heroSlot.hidden = false;
        bindLinkActions(heroSlot, dict);
      }

      if (downloadSlot) {
        downloadSlot.className = "ua-note";
        downloadSlot.innerHTML = `
          <p class="ua-note-body"></p>
          <div class="ua-note-actions">
            ${canShare ? '<button class="ua-action-btn ua-action-btn-primary" type="button" data-ua-share></button>' : ""}
            <button class="ua-action-btn" type="button" data-ua-copy-url></button>
          </div>
        `;
        downloadSlot.querySelector(".ua-note-body").textContent = dict.downloadMobileHint;
        const shareBtn = downloadSlot.querySelector("[data-ua-share]");
        if (shareBtn) shareBtn.textContent = dict.shareToMac;
        downloadSlot.querySelector("[data-ua-copy-url]").textContent = dict.copyLink;
        downloadSlot.hidden = false;
        bindLinkActions(downloadSlot, dict);
      }
      return;
    }

    if (env.os === "windows" || env.os === "linux") {
      const titleText = env.os === "windows" ? dict.windowsTitle : dict.linuxTitle;
      if (heroSlot) {
        heroSlot.className = "ua-note";
        heroSlot.innerHTML = `
          <div class="ua-note-copy">
            <p class="ua-note-title"></p>
            <p class="ua-note-body"></p>
          </div>
        `;
        heroSlot.querySelector(".ua-note-title").textContent = titleText;
        heroSlot.querySelector(".ua-note-body").textContent = dict.desktopOtherBody;
        heroSlot.hidden = false;
      }
      if (downloadSlot) {
        downloadSlot.className = "ua-note";
        downloadSlot.innerHTML = `<p class="ua-note-body"></p>`;
        downloadSlot.querySelector(".ua-note-body").textContent = dict.desktopOtherBody;
        downloadSlot.hidden = false;
      }
    }
  };

  // Run UA detection and adaptive UI setup
  const dict = getCopyDict();
  const env = detectClientEnv();
  applyEnvAttributes(env);
  renderWebViewBar(env, dict);
  renderClientNotices(env, dict);

  if (env.os === "macos" && env.arch === "unknown") {
    detectMacArch(env).then((arch) => {
      if (arch !== "unknown") {
        env.arch = arch;
        applyEnvAttributes(env);
        renderClientNotices(env, dict);
      }
    });
  }

  // Fixed overlay header scroll state
  const header = document.querySelector(".site-header");
  const syncHeader = () => {
    if (!header) return;
    header.classList.toggle("is-scrolled", window.scrollY > 8);
  };
  syncHeader();
  window.addEventListener("scroll", syncHeader, { passive: true });

  // Mobile navigation drawer
  const toggle = document.querySelector(".menu-toggle");
  const drawer = document.querySelector(".mobile-drawer");
  const pageMain = document.querySelector("main");
  const pageFooter = document.querySelector(".site-footer");
  if (toggle && drawer) {
    drawer.inert = true;

    const setOpen = (open) => {
      drawer.classList.toggle("is-open", open);
      drawer.inert = !open;
      if (pageMain) pageMain.inert = open;
      if (pageFooter) pageFooter.inert = open;
      toggle.classList.toggle("is-open", open);
      root.classList.toggle("drawer-open", open);
      toggle.setAttribute("aria-expanded", String(open));
      toggle.setAttribute("aria-label", open ? dict.menuClose : dict.menuOpen);
      document.body.style.overflow = open ? "hidden" : "";
    };

    toggle.addEventListener("click", () => {
      setOpen(!drawer.classList.contains("is-open"));
    });

    drawer.querySelectorAll("a").forEach((link) => {
      link.addEventListener("click", () => setOpen(false));
    });

    drawer.addEventListener("click", (event) => {
      if (event.target === drawer) {
        setOpen(false);
      }
    });

    document.addEventListener("keydown", (event) => {
      if (event.key === "Escape" && drawer.classList.contains("is-open")) {
        setOpen(false);
        toggle.focus();
      }
    });

    const desktopMedia = window.matchMedia("(min-width: 768px)");
    const handleViewportChange = (e) => {
      if (e.matches && drawer.classList.contains("is-open")) {
        setOpen(false);
      }
    };
    if (typeof desktopMedia.addEventListener === "function") {
      desktopMedia.addEventListener("change", handleViewportChange);
    } else if (typeof desktopMedia.addListener === "function") {
      desktopMedia.addListener(handleViewportChange);
    }
  }

  // Copy command buttons
  document.querySelectorAll("[data-copy-target]").forEach((btn) => {
    btn.addEventListener("click", async () => {
      const id = btn.getAttribute("data-copy-target");
      const target = id ? document.getElementById(id) : null;
      if (!target) return;

      const text = target.textContent ? target.textContent.trim() : "";
      if (!text) return;

      const original = btn.getAttribute("data-label") || btn.textContent;
      const done = btn.getAttribute("data-copied-label") || "COPIED";

      const ok = await copyText(text);
      if (ok) {
        btn.textContent = done;
        window.setTimeout(() => {
          btn.textContent = original;
        }, 1600);
      }
    });
  });

  // Dynamic version & build-time release changelog loader
  const INITIAL_CHANGELOG_COUNT = 6;
  const SECTION_HEADING_RE = /^(Why|What|Invariants|Verified|Notes|Breaking|Fixes|Changes):$/i;

  const appendCommitBody = (container, rawBody, dict) => {
    const body = typeof rawBody === "string" ? rawBody.trim() : "";
    if (!body) {
      const emptyP = document.createElement("p");
      emptyP.className = "changelog-paragraph";
      emptyP.textContent = dict.changelogNoBody;
      container.appendChild(emptyP);
      return;
    }

    const lines = body.split("\n");
    let currentList = null;
    let paragraphLines = [];

    const flushParagraph = () => {
      if (paragraphLines.length === 0) return;
      const p = document.createElement("p");
      p.className = "changelog-paragraph";
      p.textContent = paragraphLines.join(" ");
      container.appendChild(p);
      paragraphLines = [];
    };

    const flushList = () => {
      if (!currentList) return;
      container.appendChild(currentList);
      currentList = null;
    };

    for (const rawLine of lines) {
      const line = rawLine.trim();
      if (!line) {
        flushParagraph();
        flushList();
        continue;
      }

      if (SECTION_HEADING_RE.test(line)) {
        flushParagraph();
        flushList();
        const label = document.createElement("p");
        label.className = "changelog-section-label";
        label.textContent = line.slice(0, -1);
        container.appendChild(label);
        continue;
      }

      if (line.startsWith("- ") || line.startsWith("* ")) {
        flushParagraph();
        if (!currentList) {
          currentList = document.createElement("ul");
          currentList.className = "changelog-bullets";
        }
        const li = document.createElement("li");
        li.textContent = line.slice(2).trim();
        currentList.appendChild(li);
        continue;
      }

      if (currentList && currentList.lastElementChild) {
        currentList.lastElementChild.textContent += ` ${line}`;
      } else {
        paragraphLines.push(line);
      }
    }

    flushParagraph();
    flushList();
  };

  const createChangelogItem = (release, isFirst, dict) => {
    const details = document.createElement("details");
    details.className = "changelog-item";
    if (isFirst) details.open = true;

    const summary = document.createElement("summary");

    const meta = document.createElement("span");
    meta.className = "changelog-meta";

    const tag = document.createElement("span");
    tag.className = "changelog-tag";
    tag.textContent = release.tag || (release.version ? `v${release.version}` : "");
    meta.appendChild(tag);

    if (release.date) {
      const date = document.createElement("span");
      date.className = "changelog-date";
      date.textContent = release.date;
      meta.appendChild(date);
    }

    const title = document.createElement("span");
    title.className = "changelog-title";
    title.textContent = release.title || release.tag || "";

    const toggleIcon = document.createElement("span");
    toggleIcon.className = "changelog-toggle";
    toggleIcon.setAttribute("aria-hidden", "true");

    summary.appendChild(meta);
    summary.appendChild(title);
    summary.appendChild(toggleIcon);
    details.appendChild(summary);

    const bodyWrap = document.createElement("div");
    bodyWrap.className = "changelog-body";
    appendCommitBody(bodyWrap, release.body, dict);

    if (release.url || release.commitUrl) {
      const links = document.createElement("div");
      links.className = "changelog-links";
      if (release.url) {
        const releaseLink = document.createElement("a");
        releaseLink.className = "link-on-dark";
        releaseLink.href = release.url;
        releaseLink.rel = "noopener";
        releaseLink.textContent = dict.changelogReleaseLink;
        links.appendChild(releaseLink);
      }
      if (release.commitUrl && release.sha) {
        const commitLink = document.createElement("a");
        commitLink.className = "link-on-dark";
        commitLink.href = release.commitUrl;
        commitLink.rel = "noopener";
        commitLink.textContent = dict.changelogCommitLink(release.sha);
        links.appendChild(commitLink);
      }
      bodyWrap.appendChild(links);
    }

    details.appendChild(bodyWrap);
    return details;
  };

  const initDynamicChangelog = async (dict) => {
    const src = root.dataset.changelogSrc || "changelog.json";
    const listEl = document.querySelector("[data-changelog-list]");
    const moreBtn = document.querySelector("[data-changelog-more]");

    try {
      const res = await fetch(src, { cache: "no-cache" });
      if (!res.ok) throw new Error(`HTTP ${res.status}`);
      const data = await res.json();

      if (data && data.latest && data.latest.version) {
        const version = String(data.latest.version).trim();
        document.querySelectorAll("[data-latest-version]").forEach((el) => {
          const prefix = el.getAttribute("data-version-prefix") || "";
          el.textContent = `${prefix}${version}`;
        });
        if (data.latest.url) {
          document.querySelectorAll("[data-latest-release-link]").forEach((el) => {
            el.setAttribute("href", data.latest.url);
          });
        }
      }

      if (!listEl) return;
      const releases = Array.isArray(data && data.releases) ? data.releases : [];
      listEl.textContent = "";

      if (releases.length === 0) {
        const p = document.createElement("p");
        p.className = "changelog-status";
        p.textContent = dict.changelogEmpty;
        listEl.appendChild(p);
        return;
      }

      const initialSlice = releases.slice(0, INITIAL_CHANGELOG_COUNT);
      const restSlice = releases.slice(INITIAL_CHANGELOG_COUNT);

      initialSlice.forEach((rel, idx) => {
        listEl.appendChild(createChangelogItem(rel, idx === 0, dict));
      });

      if (moreBtn && restSlice.length > 0) {
        const labelEl = moreBtn.querySelector("span") || moreBtn;
        labelEl.textContent = dict.changelogShowMore(restSlice.length);
        moreBtn.hidden = false;
        moreBtn.addEventListener(
          "click",
          () => {
            restSlice.forEach((rel) => {
              listEl.appendChild(createChangelogItem(rel, false, dict));
            });
            moreBtn.hidden = true;
          },
          { once: true }
        );
      }
    } catch {
      if (listEl) {
        listEl.textContent = "";
        const p = document.createElement("p");
        p.className = "changelog-status";
        p.textContent = dict.changelogError;
        listEl.appendChild(p);
      }
    }
  };

  initDynamicChangelog(dict);

  // Subtle reveal on scroll (progressive enhancement)
  if (!reducedMotion && "IntersectionObserver" in window) {
    const nodes = document.querySelectorAll("[data-reveal]");
    if (nodes.length > 0) {
      root.classList.add("js-ready");
      const observer = new IntersectionObserver(
        (entries) => {
          entries.forEach((entry) => {
            if (entry.isIntersecting) {
              entry.target.classList.add("is-visible");
              observer.unobserve(entry.target);
            }
          });
        },
        { threshold: 0.06, rootMargin: "0px 0px -32px 0px" }
      );
      nodes.forEach((node) => observer.observe(node));
    }
  }
})();
