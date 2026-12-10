/// 在已打开的正文里替换文本节点，保留邮件自己的 HTML 和资源加载状态。
enum MailTranslationDOM {
    struct Translation: Equatable {
        let source: [String]
        let target: [String]
    }

    // 这份快照只存在于当前页面的隔离脚本环境。切回原文时恢复原始的空白和换行。
    private static let snapshot = #"""
    const previous = globalThis.mgmailTranslationSnapshot;
    if (previous?.entries.some(entry => !entry.node.isConnected || entry.node.data !== entry.current)) {
        // 页面更新时恢复还在的译文，保留页面自己改过的文字，再重新取样。
        for (const entry of previous.entries) {
            if (entry.node.isConnected && entry.node.data === entry.current) entry.node.data = entry.original;
        }
        delete globalThis.mgmailTranslationSnapshot;
    }
    const snapshot = globalThis.mgmailTranslationSnapshot ??= (() => {
        const source = [];
        const entries = [];
        const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
        const visible = new WeakMap();
        function isVisible(element) {
            if (!element) return true;
            if (visible.has(element)) return visible.get(element);
            const style = getComputedStyle(element);
            const value = !element.matches('script,style,noscript,template,code,kbd,samp,[translate="no"]') &&
                style.display !== 'none' && style.visibility === 'visible' &&
                style.contentVisibility !== 'hidden' && isVisible(element.parentElement);
            visible.set(element, value);
            return value;
        }
        for (let node; (node = walker.nextNode());) {
            if (!node.data.trim() || !isVisible(node.parentElement)) continue;
            const whiteSpace = getComputedStyle(node.parentElement).whiteSpace;
            const parts = /^(pre|break-spaces)/.test(whiteSpace)
                ? node.data.split(/(\r\n|\r|\n)/) : [node.data];
            const segments = parts.map(part => {
                const text = part.trim();
                if (!/\p{L}/u.test(text) || /^(?:https?:\/\/|www\.)\S+$|^[^\s@]+@[^\s@]+\.[^\s@]+$/i.test(text)) {
                    return { literal: part };
                }
                const index = source.push(text) - 1;
                return { index, before: part.slice(0, part.length - part.trimStart().length),
                         after: part.slice(part.trimEnd().length) };
            });
            if (segments.some(segment => segment.index !== undefined)) {
                entries.push({ node, original: node.data, current: node.data, segments });
            }
        }
        return { source, entries };
    })();
    """#

    static let read = #"""
    if (!document.body || document.readyState === 'loading') return null;
    """# + "\n" + snapshot + "\nreturn snapshot.source;"

    // WebKit 以参数传递译文，只写入 Text.data，邮件里的链接地址和 HTML 元素无需重建。
    static let display = #"""
    if (!document.body || document.readyState === 'loading') return null;
    if (target === null && !globalThis.mgmailTranslationSnapshot) return true;
    """# + "\n" + snapshot + "\n" + #"""
    if (target !== null && (source.length !== snapshot.source.length ||
        target.length !== source.length || !source.every((text, index) => text === snapshot.source[index]))) {
        return false;
    }
    for (const entry of snapshot.entries) {
        entry.current = target === null ? entry.original : entry.segments.map(segment =>
            segment.literal ?? segment.before + target[segment.index] + segment.after
        ).join('');
        entry.node.data = entry.current;
    }
    return true;
    """#
}
