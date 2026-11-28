import { useRef, useState } from 'react';
import type { PointerEvent } from 'react';
import type { Rectangle } from './useVirtualAssetGrid';

type Point = { x: number; y: number };

export function useMarquee(checked: Set<string>, findAssets: (area: Rectangle) => string[],
  select: (ids: string[], previous: Set<string>) => void, onClear: () => void) {
  const active = useRef<{ start: Point; pointer: Point; previous: Set<string>; pointerId: number; moved: boolean; hasModifier: boolean } | null>(null);
  const [rectangle, setRectangle] = useState<Rectangle | null>(null);

  function point(viewport: HTMLDivElement, pointer: Point) {
    const rect = viewport.getBoundingClientRect();
    return {
      x: Math.max(0, Math.min(viewport.clientWidth, pointer.x - rect.left)) + viewport.scrollLeft,
      y: Math.max(0, Math.min(viewport.clientHeight, pointer.y - rect.top)) + viewport.scrollTop,
    };
  }

  function start(event: PointerEvent<HTMLDivElement>) {
    if (event.button !== 0 || !(event.target instanceof Element)
      || event.target.closest('article, button, input, .empty-state')) return;
    const hasModifier = event.metaKey || event.ctrlKey || event.shiftKey;
    const pointer = { x: event.clientX, y: event.clientY };
    active.current = { start: point(event.currentTarget, pointer), pointer, pointerId: event.pointerId, moved: false, hasModifier,
      previous: hasModifier ? new Set(checked) : new Set() };
    event.currentTarget.setPointerCapture(event.pointerId);
  }

  function move(event: PointerEvent<HTMLDivElement>) {
    if (!active.current || event.pointerId !== active.current.pointerId) return;
    active.current.pointer = { x: event.clientX, y: event.clientY };
    update(event.currentTarget);
  }

  function update(viewport: HTMLDivElement) {
    const gesture = active.current;
    if (!gesture) return;
    const current = point(viewport, gesture.pointer);
    const startPoint = gesture.start;
    if (!gesture.moved && Math.hypot(current.x - startPoint.x, current.y - startPoint.y) < 5) return;
    gesture.moved = true;
    const area = { x: Math.min(current.x, startPoint.x), y: Math.min(current.y, startPoint.y),
      width: Math.abs(startPoint.x - current.x), height: Math.abs(startPoint.y - current.y) };
    setRectangle(area);
    select(findAssets(area), gesture.previous);
  }

  function scroll(viewport: HTMLDivElement) {
    if (active.current?.moved) update(viewport);
  }

  function end(event: PointerEvent<HTMLDivElement>) {
    if (active.current && event.type === 'pointerup' && !active.current.moved && !active.current.hasModifier && checked.size > 0) {
      onClear();
    }
    active.current = null;
    setRectangle(null);
  }

  return { rectangle, start, move, end, scroll };
}
