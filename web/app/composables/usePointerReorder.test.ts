import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { usePointerReorder } from './usePointerReorder';

// Two lists side by side: rows 0..3 in group "a", one row in group "b".
function mountList(): HTMLElement[] {
  document.body.innerHTML = `
    <ol data-reorder-group="a">
      <li data-reorder-index="0"><span class="h">h</span></li>
      <li data-reorder-index="1"><span class="t">t</span></li>
      <li data-reorder-index="2"></li>
      <li data-reorder-index="3"></li>
    </ol>
    <ol data-reorder-group="b"><li data-reorder-index="0"></li></ol>`;
  return [...document.querySelectorAll<HTMLElement>('[data-reorder-group="a"] li')];
}

function pe(type: string, init: { x?: number; y?: number; target?: Element; button?: number; pointerType?: string } = {}): PointerEvent {
  const e = new MouseEvent(type, { clientX: init.x ?? 0, clientY: init.y ?? 400, button: init.button ?? 0, bubbles: true, cancelable: true }) as PointerEvent;
  Object.defineProperty(e, 'pointerType', { value: init.pointerType ?? 'touch' });
  if (init.target) Object.defineProperty(e, 'target', { value: init.target });
  return e;
}

describe('usePointerReorder', () => {
  let hit: Element | null = null;
  let overlay: Element | null = null;

  beforeEach(() => {
    hit = null;
    overlay = null;
    document.elementsFromPoint = vi.fn(() => [overlay, hit].filter((e): e is Element => e !== null));
    vi.spyOn(window, 'requestAnimationFrame').mockImplementation(() => 1);
    vi.spyOn(window, 'cancelAnimationFrame').mockImplementation(() => undefined);
  });
  afterEach(() => {
    vi.restoreAllMocks();
    document.body.innerHTML = '';
  });

  it('moves from the pressed row to the row under the pointer on release', () => {
    const rows = mountList();
    const onMove = vi.fn();
    const r = usePointerReorder('a', onMove);
    r.start(0, pe('pointerdown', { target: rows[0]!.firstElementChild! }));
    expect(r.dragFrom.value).toBe(0);
    hit = rows[2]!;
    window.dispatchEvent(pe('pointermove'));
    expect(r.dragOver.value).toBe(2);
    // Child of a row resolves to that row.
    hit = rows[1]!.firstElementChild;
    window.dispatchEvent(pe('pointermove'));
    expect(r.dragOver.value).toBe(1);
    window.dispatchEvent(pe('pointerup'));
    expect(onMove).toHaveBeenCalledWith(0, 1);
    expect(r.dragFrom.value).toBeNull();
    expect(r.dragOver.value).toBeNull();
  });

  it('ignores rows of another group and gaps between rows', () => {
    const rows = mountList();
    const onMove = vi.fn();
    const r = usePointerReorder('a', onMove);
    r.start(1, pe('pointerdown', { target: rows[1]! }));
    hit = rows[3]!;
    window.dispatchEvent(pe('pointermove'));
    hit = document.querySelector('[data-reorder-group="b"] li');
    window.dispatchEvent(pe('pointermove'));
    hit = document.body;
    window.dispatchEvent(pe('pointermove'));
    expect(r.dragOver.value).toBe(3); // last valid target is kept
    window.dispatchEvent(pe('pointerup'));
    expect(onMove).toHaveBeenCalledWith(1, 3);
  });

  it('sees rows through an overlay on top (toast, player bar)', () => {
    const rows = mountList();
    const onMove = vi.fn();
    const r = usePointerReorder('a', onMove);
    r.start(3, pe('pointerdown', { target: rows[3]! }));
    overlay = document.body.appendChild(document.createElement('div'));
    hit = rows[0]!;
    window.dispatchEvent(pe('pointermove'));
    window.dispatchEvent(pe('pointerup'));
    expect(onMove).toHaveBeenCalledWith(3, 0);
  });

  it('does nothing when released on the same row', () => {
    const rows = mountList();
    const onMove = vi.fn();
    const r = usePointerReorder('a', onMove);
    r.start(2, pe('pointerdown', { target: rows[2]! }));
    window.dispatchEvent(pe('pointerup'));
    expect(onMove).not.toHaveBeenCalled();
  });

  it('cancels on pointercancel and on Escape', () => {
    const rows = mountList();
    const onMove = vi.fn();
    const r = usePointerReorder('a', onMove);
    r.start(0, pe('pointerdown', { target: rows[0]! }));
    hit = rows[3]!;
    window.dispatchEvent(pe('pointermove'));
    window.dispatchEvent(pe('pointercancel'));
    expect(r.dragFrom.value).toBeNull();

    r.start(0, pe('pointerdown', { target: rows[0]! }));
    window.dispatchEvent(pe('pointermove'));
    window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape' }));
    expect(r.dragFrom.value).toBeNull();
    window.dispatchEvent(pe('pointerup'));
    expect(onMove).not.toHaveBeenCalled();
  });

  it('ignores secondary mouse buttons', () => {
    const rows = mountList();
    const r = usePointerReorder('a', vi.fn());
    r.start(0, pe('pointerdown', { target: rows[0]!, pointerType: 'mouse', button: 2 }));
    expect(r.dragFrom.value).toBeNull();
  });
});
