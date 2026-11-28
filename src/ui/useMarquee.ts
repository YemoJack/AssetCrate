import { useRef, useState } from 'react';
import type { PointerEvent } from 'react';

type Point = { x: number; y: number };
type Rectangle = Point & { width: number; height: number };

export function useMarquee(checked: Set<string>, select: (ids: string[], previous: Set<string>) => void, onClear: () => void) {
  const active = useRef<{ start: Point; previous: Set<string>; pointerId: number; moved: boolean; hasModifier: boolean } | null>(null);
  const [rectangle, setRectangle] = useState<Rectangle | null>(null);

  function point(event: PointerEvent<HTMLDivElement>) {
    const viewport = event.currentTarget.getBoundingClientRect();
    return { x: event.clientX - viewport.left + event.currentTarget.scrollLeft, y: event.clientY - viewport.top + event.currentTarget.scrollTop };
  }

  function start(event: PointerEvent<HTMLDivElement>) {
    if (event.button !== 0 || !(event.target instanceof Element)
      || event.target.closest('article, button, input, .empty-state')) return;
    const hasModifier = event.metaKey || event.ctrlKey || event.shiftKey;
    active.current = { start: point(event), pointerId: event.pointerId, moved: false, hasModifier,
      previous: hasModifier ? new Set(checked) : new Set() };
    event.currentTarget.setPointerCapture(event.pointerId);
  }

  function move(event: PointerEvent<HTMLDivElement>) {
    if (!active.current || event.pointerId !== active.current.pointerId) return;
    const current = point(event);
    const startPoint = active.current.start;
    if (!active.current.moved && Math.hypot(current.x - startPoint.x, current.y - startPoint.y) < 5) return;
    active.current.moved = true;
    const area = { x: Math.min(current.x, startPoint.x), y: Math.min(current.y, startPoint.y),
      width: Math.abs(startPoint.x - current.x), height: Math.abs(startPoint.y - current.y) };
    setRectangle(area);
    const grid = event.currentTarget;
    const viewport = grid.getBoundingClientRect();
    const ids = Array.from(grid.querySelectorAll<HTMLElement>('[data-asset-id]')).filter((card) => {
      const rect = card.getBoundingClientRect();
      const left = rect.left - viewport.left + grid.scrollLeft;
      const top = rect.top - viewport.top + grid.scrollTop;
      return area.x <= left + rect.width && area.x + area.width >= left && area.y <= top + rect.height && area.y + area.height >= top;
    }).flatMap((card) => card.dataset.assetId ? [card.dataset.assetId] : []);
    select(ids, active.current.previous);
  }

  function end(event: PointerEvent<HTMLDivElement>) {
    if (active.current && event.type === 'pointerup' && !active.current.moved && !active.current.hasModifier && checked.size > 0) {
      onClear();
    }
    active.current = null;
    setRectangle(null);
  }

  return { rectangle, start, move, end };
}
