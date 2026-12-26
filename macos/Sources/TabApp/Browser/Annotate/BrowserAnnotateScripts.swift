import Foundation

/// The page side of Annotate. The overlay runs in Tab's own script world, so
/// the page can't call it or read what it posts; `sourceAt` runs in the
/// page's world, where frameworks keep their component data.
enum BrowserAnnotateScripts {
    static let handler = "tabAnnotate"

    /// `body` with the overlay as `T`, installing it when the page has none.
    static func call(_ body: String) -> String {
        "\(runtime)\nconst T = window.__tabAnnotate;\n\(body)"
    }

    static func start(accent: String) -> String { call("T.start(\(BrowserScripts.literal(accent))); return null;") }
    static let stop = "window.__tabAnnotate?.stop(); return null;"
    static let release = "window.__tabAnnotate?.release(); return null;"

    /// Hides the overlay while the page's picture is taken; the frames let the page draw without it.
    static func hide(_ hidden: Bool) -> String {
        "const T = window.__tabAnnotate; if (!T) return null; T.hide(\(hidden));\n"
            + "await Promise.race([new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done))), new Promise(done => setTimeout(done, 150))]);\nreturn null;"
    }

    /// Shows a numbered marker on each note's element. `bind` names the note
    /// just made on the element last chosen, found again without its selector.
    static func markers(_ notes: [(id: String, number: Int, selector: String)], bind: String?, accent: String) -> String {
        let list = notes.map {
            "{ id: \(BrowserScripts.literal($0.id)), number: \($0.number), selector: \(BrowserScripts.literal($0.selector)) }"
        }
        return call("T.markers([\(list.joined(separator: ", "))], \(bind.map(BrowserScripts.literal) ?? "null"), \(BrowserScripts.literal(accent))); return null;")
    }

    private static let runtime = #"""
    if (!window.__tabAnnotate) {
      const post = message => window.webkit.messageHandlers.tabAnnotate.postMessage(message);
      // Styles go through CSSOM: a page's content security policy can refuse style elements.
      const make = (parent, styles) => {
        const node = document.createElement('div');
        node.style.setProperty('all', 'initial');
        for (const [name, value] of Object.entries(styles)) node.style.setProperty(name, value);
        parent.appendChild(node);
        return node;
      };
      const host = document.createElement('div');
      host.setAttribute('aria-hidden', 'true');
      for (const [name, value] of Object.entries({
        all: 'initial', position: 'fixed', inset: '0', width: '100%', height: '100%', margin: '0', padding: '0', border: '0',
        background: 'transparent', overflow: 'visible', 'pointer-events': 'none', 'z-index': '2147483647',
      })) host.style.setProperty(name, value, 'important');
      const root = host.attachShadow({ mode: 'closed' });
      const box = make(root, { position: 'fixed', display: 'none', 'box-sizing': 'border-box', 'border-radius': '3px', 'pointer-events': 'none' });
      const tip = make(root, {
        position: 'fixed', display: 'none', padding: '2px 6px', 'border-radius': '4px', color: 'white', 'max-width': '320px',
        font: '11px -apple-system, system-ui, sans-serif', 'white-space': 'nowrap', overflow: 'hidden', 'text-overflow': 'ellipsis', 'pointer-events': 'none',
      });
      const pins = make(root, { 'pointer-events': 'none' });
      let accent = '#0a84ff', active = false, hovered = null, chosen = null, frame = 0;
      let notes = [];
      const elements = new Map();

      // Text on the accent: black on a light one.
      const ink = () => {
        const [r, g, b] = [1, 3, 5].map(at => parseInt(accent.slice(at, at + 2), 16));
        return r * 0.299 + g * 0.587 + b * 0.114 > 150 ? 'black' : 'white';
      };
      const attach = () => {
        if (!host.isConnected) document.documentElement.appendChild(host);
        // The top layer, above a page's open dialogs.
        try { host.popover = 'manual'; if (host.matches(':popover-open')) host.hidePopover(); host.showPopover(); } catch {}
      };
      const clip = (value, limit) => String(value ?? '').slice(0, limit);
      const secret = /access_token|auth_token|api_?key|client_secret|oauth_state|x-amz-|session_?id|csrf|secret|password|passwd/i;
      const address = value => {
        try {
          const url = new URL(value, location.href);
          return /^(https?|file):$/.test(url.protocol) ? url.origin === 'null' ? url.pathname : url.origin + url.pathname : '';
        } catch { return ''; }
      };
      const skipped = /^(script|style|noscript|template|textarea|select)$/;
      const textOf = (node, limit) => {
        if (skipped.test(node.localName)) return '';
        const walker = document.createTreeWalker(node, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, child =>
          child.nodeType === 1 && (skipped.test(child.localName) || child.checkVisibility?.() === false && getComputedStyle(child).display === 'none')
            ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT);
        let text = '', seen = 0;
        while (text.length < limit && seen++ < 400 && walker.nextNode()) {
          if (walker.currentNode.nodeType === 3) text += ' ' + clip(walker.currentNode.nodeValue, limit);
        }
        return clip(text.replace(/\s+/g, ' ').trim(), limit);
      };
      const stable = node => Array.from(node.classList).filter(name => name.length <= 60 && !secret.test(name)
        && !/^css-[a-z0-9]+$/i.test(name) && !(name.length >= 12 && /\d/.test(name) && /[A-Z]/.test(name)));
      const part = node => node.localName + (node.id && !secret.test(node.id) ? '#' + CSS.escape(node.id)
        : stable(node).slice(0, 2).map(name => '.' + CSS.escape(name)).join(''));
      const only = (scope, selector) => { try { return scope.querySelectorAll(selector).length === 1; } catch { return false; } };
      const local = node => {
        const scope = node.getRootNode();
        for (const name of ['data-testid', 'data-test', 'data-cy']) {
          const value = node.getAttribute(name);
          if (value && only(scope, `[${name}="${CSS.escape(value)}"]`)) return `[${name}="${CSS.escape(value)}"]`;
        }
        const parts = [];
        for (let current = node; current && current.nodeType === 1 && parts.length < 14; current = current.parentElement) {
          let own = part(current);
          const twins = current.parentElement ? Array.from(current.parentElement.children).filter(child => child.localName === current.localName) : [];
          if (twins.length > 1 && !only(scope, [own, ...parts].join(' > '))) own += `:nth-of-type(${twins.indexOf(current) + 1})`;
          parts.unshift(own);
          if (only(scope, parts.join(' > '))) break;
        }
        return parts.join(' > ');
      };
      // Each shadow root adds a step, joined with ` >>> `.
      const selectorOf = node => {
        const steps = [];
        for (let current = node; current;) {
          steps.unshift(local(current));
          const scope = current.getRootNode();
          current = scope instanceof ShadowRoot ? scope.host : null;
        }
        return steps.join(' >>> ');
      };
      const find = selector => {
        let scope = document, node = null;
        for (const step of selector.split(' >>> ')) {
          try { node = scope?.querySelector(step) ?? null; } catch { return null; }
          scope = node?.shadowRoot;
        }
        return node;
      };
      const nameOf = node => {
        const labelled = (node.getAttribute('aria-labelledby') ?? '').split(/\s+/, 8).filter(Boolean)
          .map(id => node.getRootNode().getElementById?.(id)).filter(Boolean).map(label => textOf(label, 100)).join(' ');
        const label = node.labels?.[0] ? textOf(node.labels[0], 100) : '';
        const own = /^(a|button|label|summary|h[1-6]|th|option)$/.test(node.localName) ? textOf(node, 100) : '';
        return clip(node.getAttribute('aria-label') || labelled || label || node.getAttribute('alt') || own
          || node.getAttribute('title') || node.getAttribute('placeholder') || '', 200);
      };
      // Only attributes that say what an element is; never `value`, which can hold what was typed.
      const kept = /^(id|class|name|type|role|href|src|alt|title|placeholder|for|action|method|data-testid|data-test|data-cy|aria-[a-z]+)$/;
      const voids = /^(area|base|br|col|embed|hr|img|input|link|meta|source|track|wbr)$/;
      const htmlOf = (node, limit) => {
        let html = '';
        const walk = (current, depth) => {
          if (html.length > limit || depth > 40) return;
          if (current.nodeType === 3) {
            html += clip(current.nodeValue, limit).replace(/\s+/g, ' ').replace(/&/g, '&amp;').replace(/</g, '&lt;');
            return;
          }
          if (current.nodeType !== 1 || /^(script|style|noscript|template)$/.test(current.localName)) return;
          html += '<' + current.localName;
          for (const { name, value } of Array.from(current.attributes).slice(0, 40)) {
            if (!kept.test(name)) continue;
            const shown = secret.test(value) ? '[redacted]' : /^(href|src|action)$/.test(name) ? address(value) : clip(value, 300);
            html += ` ${name}="${shown.replace(/"/g, '&quot;')}"`;
          }
          html += '>';
          if (voids.test(current.localName)) return;
          if (current.localName !== 'textarea') for (const child of current.childNodes) { if (html.length > limit) break; walk(child, depth + 1); }
          html += `</${current.localName}>`;
        };
        walk(node, 0);
        return clip(html, limit);
      };
      const describe = node => {
        const rect = node.getBoundingClientRect(), computed = getComputedStyle(node), styles = {};
        for (const name of STYLES) styles[name] = clip(computed.getPropertyValue(name), 400);
        const path = [];
        for (let current = node; current && current !== document.documentElement && path.length < 12;
             current = current.parentElement ?? current.getRootNode().host) path.unshift(part(current));
        const nearby = [];
        for (let before = node.previousElementSibling, after = node.nextElementSibling, seen = 0;
             (before || after) && nearby.length < 6 && seen < 40; seen++) {
          for (const sibling of [before, after]) {
            if (!sibling || sibling === host || !sibling.getClientRects().length) continue;
            const text = textOf(sibling, 60);
            nearby.push(part(sibling) + (text ? ` "${text}"` : ''));
          }
          before = before?.previousElementSibling; after = after?.nextElementSibling;
        }
        return {
          tag: node.localName, name: nameOf(node), selector: selectorOf(node), text: textOf(node, 400), path: path.join(' > '),
          classes: clip(node.getAttribute('class'), 1000), html: htmlOf(node, 8192), styles, nearby,
          bounds: { x: rect.x, y: rect.y, width: rect.width, height: rect.height, viewportWidth: innerWidth, viewportHeight: innerHeight },
        };
      };

      const place = () => {
        const target = chosen ?? hovered;
        const rect = target?.isConnected ? target.getBoundingClientRect() : null;
        if (!rect) { box.style.display = tip.style.display = 'none'; }
        else {
          for (const [name, value] of Object.entries({
            display: 'block', left: rect.x + 'px', top: rect.y + 'px', width: rect.width + 'px', height: rect.height + 'px',
            border: `2px solid ${accent}`, background: accent + '1f',
          })) box.style.setProperty(name, value);
          const name = nameOf(target);
          tip.textContent = clip(part(target), 60) + (name ? ` “${clip(name, 40)}”` : '') + `  ${Math.round(rect.width)}×${Math.round(rect.height)}`;
          tip.style.setProperty('display', chosen ? 'none' : 'block');
          tip.style.setProperty('background', accent);
          tip.style.setProperty('color', ink());
          tip.style.setProperty('left', Math.max(4, Math.min(rect.x, innerWidth - tip.offsetWidth - 4)) + 'px');
          tip.style.setProperty('top', (rect.y >= 24 ? rect.y - 22 : Math.min(rect.bottom + 4, innerHeight - 22)) + 'px');
        }
        for (const note of notes) {
          let node = elements.get(note.id);
          if (!node?.isConnected) { node = find(note.selector); if (node) elements.set(note.id, node); }
          const area = node?.getClientRects().length ? node.getBoundingClientRect() : null;
          note.pin.style.setProperty('display', area ? 'block' : 'none');
          if (!area) continue;
          note.pin.style.setProperty('left', Math.max(0, Math.min(area.right - 10, innerWidth - 20)) + 'px');
          note.pin.style.setProperty('top', (area.top - 10 < 0 && area.bottom > 0 ? 0 : area.top - 10) + 'px');
        }
      };
      const refresh = () => { if (!frame) frame = requestAnimationFrame(() => { frame = 0; place(); }); };
      const observer = new MutationObserver(refresh);
      const watch = () => {
        observer.disconnect();
        for (const [target, type] of [[window, 'scroll'], [window, 'resize']]) {
          target.removeEventListener(type, refresh, true);
          if (active || notes.length) target.addEventListener(type, refresh, true);
        }
        if (notes.length) observer.observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ['class', 'style', 'hidden', 'open'] });
      };

      const hit = (x, y) => {
        let node = document.elementFromPoint(x, y);
        while (node?.shadowRoot) {
          const inner = node.shadowRoot.elementFromPoint(x, y);
          if (!inner || inner === node) break;
          node = inner;
        }
        return node;
      };
      const swallow = event => { event.preventDefault(); event.stopImmediatePropagation(); };
      const onPointer = event => {
        if (!event.isTrusted) return;
        const node = hit(event.clientX, event.clientY);
        if (node === host) return;
        event.stopImmediatePropagation();
        if (event.type === 'pointermove') {
          if (node !== hovered) { hovered = node; place(); }
          return;
        }
        event.preventDefault();
        if (event.type !== 'pointerup' || event.button !== 0 || !node) return;
        chosen = node;
        place();
        post({ type: 'pick', element: describe(node), point: { x: event.clientX, y: event.clientY } });
      };
      const onMouse = event => { if (event.isTrusted && hit(event.clientX, event.clientY) !== host) swallow(event); };
      const onLeave = event => { if (!event.relatedTarget) { hovered = null; place(); } };
      const listeners = [['pointermove', onPointer], ['pointerdown', onPointer], ['pointerup', onPointer], ['mousedown', onMouse],
                         ['mouseup', onMouse], ['click', onMouse], ['dblclick', onMouse], ['auxclick', onMouse], ['mouseout', onLeave]];

      window.__tabAnnotate = {
        start(color) {
          accent = color;
          attach();
          document.activeElement?.blur?.();
          if (!active) for (const [type, handler] of listeners) window.addEventListener(type, handler, true);
          active = true;
          watch();
        },
        stop() {
          for (const [type, handler] of listeners) window.removeEventListener(type, handler, true);
          active = false; hovered = chosen = null;
          watch(); place();
          if (!notes.length) host.remove();
        },
        release() { chosen = null; place(); },
        // Not visibility, which the children's `all: initial` would bring back.
        hide(hidden) { host.style.setProperty('opacity', hidden ? '0' : '1', 'important'); },
        markers(list, bind, color) {
          accent = color;
          if (bind && chosen) elements.set(bind, chosen);
          for (const id of [...elements.keys()]) if (!list.some(note => note.id === id)) elements.delete(id);
          pins.replaceChildren();
          notes = list.map(note => {
            const pin = make(pins, {
              position: 'fixed', display: 'none', width: '20px', height: '20px', 'border-radius': '10px', background: accent, color: ink(),
              font: '600 11px/20px -apple-system, system-ui, sans-serif', 'text-align': 'center', cursor: 'pointer',
              'pointer-events': 'auto', 'box-shadow': '0 1px 4px rgba(0,0,0,.35)',
            });
            pin.textContent = note.number;
            pin.addEventListener('click', event => { if (event.isTrusted) { swallow(event); const area = pin.getBoundingClientRect(); post({ type: 'marker', id: note.id, bounds: { x: area.x, y: area.y, width: area.width, height: area.height } }); } });
            return { ...note, pin };
          });
          if (notes.length) { if (!host.isConnected) attach(); }
          else if (!active) host.remove();
          watch(); place();
        },
      };
    }
    """#.replacingOccurrences(of: "of STYLES", with: "of [" + BrowserElementContext.styleNames.map(BrowserScripts.literal).joined(separator: ", ") + "]")

    /// The source file and components of what is at a point, from the data
    /// React, Vue and Svelte keep on elements in development. It runs beside
    /// the page's scripts, which can answer anything, so the caller bounds it.
    static func sourceAt(x: Double, y: Double) -> String {
        "const x = \(x), y = \(y);\n" + #"""
        let node = document.elementFromPoint(x, y);
        while (node?.shadowRoot) {
          const inner = node.shadowRoot.elementFromPoint(x, y);
          if (!inner || inner === node) break;
          node = inner;
        }
        const clean = path => String(path).slice(0, 1000).replace(/[?#].*$/, '')
          .replace(/^(webpack-internal|webpack|turbopack):\/\/\/?(\[project\]\/)?/, '').replace(/^https?:\/\/[^/]+\//, '')
          .replace(/^\/?@fs\//, '/').replace(/^file:\/\//, '').replace(/^\([^)]+\)\/\.\//, '').replace(/^\.\//, '');
        const nameOf = type => typeof type === 'function' ? type.displayName || type.name
          : type && typeof type === 'object' ? type.displayName || nameOf(type.render) || nameOf(type.type) : null;
        const components = [];
        let source = null;
        const add = name => {
          if (typeof name === 'string' && name.length > 2 && components.length < 6 && !components.includes(name)
              && !/^(Fragment|Root|Routes?|Outlet|Suspense|Profiler)$|(Boundary|Router|Provider|Consumer|Context)$/.test(name)) components.push(name);
        };
        for (let current = node, up = 0; current && up < 12 && !components.length && !source; current = current.parentElement, up++) {
          const key = Object.keys(current).find(name => name.startsWith('__reactFiber$') || name.startsWith('__reactInternalInstance$'));
          for (let fiber = key ? current[key] : null, depth = 0; fiber && depth < 40; fiber = fiber.return, depth++) {
            add(nameOf(fiber.type));
            const at = fiber._debugSource;
            if (!source && at?.fileName) source = clean(at.fileName) + (at.lineNumber ? ':' + at.lineNumber : '');
            // React 19 keeps the stack that made the element. Its lines are the served file's, so only the file is told.
            if (!source && fiber._debugStack?.stack) {
              const file = String(fiber._debugStack.stack).slice(0, 8000).match(/(?:https?|webpack-internal|file):\/\/[^\s)]+?(?=:\d+:\d+)/g)
                ?.find(url => !/node_modules|react-dom|jsx-(dev-)?runtime|\/\.vite\/|\/chunks?[-/]/.test(url));
              if (file) source = clean(file);
            }
          }
          for (let vue = current.__vueParentComponent, depth = 0; vue && depth < 20; vue = vue.parent, depth++) {
            add(vue.type?.name || vue.type?.__name);
            if (!source && vue.type?.__file) source = clean(vue.type.__file);
          }
          const svelte = current.__svelte_meta?.loc;
          if (!source && svelte?.file) source = clean(svelte.file) + (Number.isFinite(svelte.line) ? ':' + svelte.line : '');
        }
        return { source, components: components.reverse().map(name => `<${name}>`).join(' ') };
        """#
    }
}
