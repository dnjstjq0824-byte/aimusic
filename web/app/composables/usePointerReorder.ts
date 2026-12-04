import { getCurrentInstance, onBeforeUnmount, ref } from 'vue';

/**
 * Drag-to-reorder for lists, on Pointer Events (mouse, touch and pen alike).
 * HTML5 drag-and-drop never fires on touch screens, so this replaces it.
 *
 * Template contract:
 *  - the list root carries `data-reorder-group="<group>"`
 *  - each row carries `data-reorder-index="<i>"`
 *  - the handle calls `start(i, $event)` on `pointerdown` and has
 *    `touch-action: none` (`touch-none`) so a touch drag does not scroll.
 * While a drag runs the page auto-scrolls near the edges of the nearest
 * scrolling ancestor (or the window). Escape or pointercancel aborts.
 */
export function usePointerReorder(group: string, onMove: (from: number, to: number) => void) {
  const dragFrom = ref<number | null>(null);
  const dragOver = ref<number | null>(null);

  let lastX = 0;
  let lastY = 0;
  let scroller: HTMLElement | null = null;
  let raf = 0;

  // Every layer under the pointer, top first: a toast or the fixed player bar
  // over a row must not hide it as a drop target.
  function rowAt(x: number, y: number): number | null {
    for (const hit of document.elementsFromPoint(x, y)) {
      const el = hit.closest<HTMLElement>('[data-reorder-index]');
      if (!el || el.closest('[data-reorder-group]')?.getAttribute('data-reorder-group') !== group) continue;
      const i = Number(el.dataset.reorderIndex);
      if (Number.isInteger(i)) return i;
    }
    return null;
  }

  function scrollParent(el: Element | null): HTMLElement | null {
    for (let n = el?.parentElement ?? null; n; n = n.parentElement) {
      const oy = getComputedStyle(n).overflowY;
      if ((oy === 'auto' || oy === 'scroll') && n.scrollHeight > n.clientHeight) return n;
    }
    return null; // window
  }

  function track(): void {
    const over = rowAt(lastX, lastY);
    if (over !== null) dragOver.value = over;
  }

  // Edge auto-scroll. Window zones are wider: sticky header on top, player
  // bar (and the mobile tab bar) on the bottom cover part of the viewport.
  function tick(): void {
    raf = 0;
    if (dragFrom.value === null) return;
    let top: number;
    let bottom: number;
    let zoneTop: number;
    let zoneBottom: number;
    if (scroller) {
      const r = scroller.getBoundingClientRect();
      top = r.top;
      bottom = r.bottom;
      zoneTop = 48;
      zoneBottom = 48;
    } else {
      top = 0;
      bottom = window.innerHeight;
      zoneTop = 120;
      zoneBottom = 180;
    }
    let dy = 0;
    if (lastY < top + zoneTop) dy = -Math.ceil(((top + zoneTop - lastY) / zoneTop) * 14);
    else if (lastY > bottom - zoneBottom) dy = Math.ceil(((lastY - (bottom - zoneBottom)) / zoneBottom) * 14);
    if (dy !== 0) {
      if (scroller) scroller.scrollTop += dy;
      else window.scrollBy(0, dy);
      track();
    }
    raf = window.requestAnimationFrame(tick);
  }

  function onPointerMove(e: PointerEvent): void {
    lastX = e.clientX;
    lastY = e.clientY;
    track();
  }

  function finish(commit: boolean): void {
    const from = dragFrom.value;
    const to = dragOver.value;
    dragFrom.value = null;
    dragOver.value = null;
    scroller = null;
    if (raf) window.cancelAnimationFrame(raf);
    raf = 0;
    window.removeEventListener('pointermove', onPointerMove);
    window.removeEventListener('pointerup', onPointerUp);
    window.removeEventListener('pointercancel', onPointerCancel);
    window.removeEventListener('keydown', onKeydown, true);
    if (commit && from !== null && to !== null && from !== to) onMove(from, to);
  }

  function onPointerUp(): void {
    finish(true);
  }
  function onPointerCancel(): void {
    finish(false);
  }
  function onKeydown(e: KeyboardEvent): void {
    if (e.key !== 'Escape') return;
    // Cancel the drag only (not the drawer/dialog the list sits in).
    e.stopPropagation();
    e.preventDefault();
    finish(false);
  }

  function start(index: number, e: PointerEvent): void {
    if (dragFrom.value !== null) return;
    if (e.pointerType === 'mouse' && e.button !== 0) return;
    e.preventDefault(); // no text selection / native image drag
    dragFrom.value = index;
    dragOver.value = index;
    lastX = e.clientX;
    lastY = e.clientY;
    scroller = scrollParent(e.target instanceof Element ? e.target : null);
    window.addEventListener('pointermove', onPointerMove);
    window.addEventListener('pointerup', onPointerUp);
    window.addEventListener('pointercancel', onPointerCancel);
    window.addEventListener('keydown', onKeydown, true);
    raf = window.requestAnimationFrame(tick);
  }

  if (getCurrentInstance()) onBeforeUnmount(() => finish(false));

  return { dragFrom, dragOver, start };
}
