(() => {
  const root = document.documentElement;
  const reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)").matches;

  // Fixed overlay header scroll state
  const header = document.querySelector(".site-header");
  const syncHeader = () => {
    if (!header) return;
    header.classList.toggle("is-scrolled", window.scrollY > 36);
  };
  syncHeader();
  window.addEventListener("scroll", syncHeader, { passive: true });

  // Mobile navigation drawer
  const toggle = document.querySelector(".menu-toggle");
  const drawer = document.querySelector(".mobile-drawer");
  if (toggle && drawer) {
    const setOpen = (open) => {
      drawer.classList.toggle("is-open", open);
      drawer.setAttribute("aria-hidden", String(!open));
      toggle.setAttribute("aria-expanded", String(open));
      document.body.style.overflow = open ? "hidden" : "";
    };

    toggle.addEventListener("click", () => {
      const isOpen = drawer.classList.contains("is-open");
      setOpen(!isOpen);
    });

    drawer.querySelectorAll("a").forEach((link) => {
      link.addEventListener("click", () => setOpen(false));
    });

    document.addEventListener("keydown", (event) => {
      if (event.key === "Escape" && drawer.classList.contains("is-open")) {
        setOpen(false);
        toggle.focus();
      }
    });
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

      try {
        await navigator.clipboard.writeText(text);
        btn.textContent = done;
        window.setTimeout(() => {
          btn.textContent = original;
        }, 1600);
      } catch {
        // Clipboard API unavailable in insecure context; leave text selectable
      }
    });
  });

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
        { threshold: 0.08, rootMargin: "0px 0px -40px 0px" }
      );
      nodes.forEach((node) => observer.observe(node));
    }
  }
})();
