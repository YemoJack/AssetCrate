import { useLayoutEffect, useRef, useState } from 'react';

export type Rectangle = { x: number; y: number; width: number; height: number };

type Layout = {
  columns: number;
  gap: number;
  cardWidth: number;
  cardHeight: number;
  left: number;
  top: number;
  viewportHeight: number;
};

const overscan = 2;

function measure(viewport: HTMLDivElement, grid: HTMLDivElement, tileSize: number): Layout {
  const rules = getComputedStyle(grid);
  const gap = parseFloat(rules.getPropertyValue('--asset-gap'));
  const fixedColumns = parseInt(rules.getPropertyValue('--asset-columns'), 10);
  const border = parseFloat(rules.getPropertyValue('--asset-border-width')) * 2;
  const metaHeight = parseFloat(rules.getPropertyValue('--asset-meta-height'));
  const listThumbWidth = parseFloat(rules.getPropertyValue('--asset-list-thumb-width'));
  const width = grid.getBoundingClientRect().width;
  const columns = fixedColumns || Math.max(1, Math.floor((width + gap) / (tileSize + gap)));
  const cardWidth = Math.max(0, (width - (columns - 1) * gap) / columns);
  const cardHeight = grid.classList.contains('list-view')
    ? listThumbWidth * 0.75 + border
    : Math.max(0, cardWidth - border) * 0.75 + metaHeight + border;
  return { columns, gap, cardWidth, cardHeight, left: grid.offsetLeft, top: grid.offsetTop, viewportHeight: viewport.clientHeight };
}

function cardPosition(layout: Layout, index: number) {
  return {
    x: (index % layout.columns) * (layout.cardWidth + layout.gap),
    y: Math.floor(index / layout.columns) * (layout.cardHeight + layout.gap),
  };
}

function visibleRows(layout: Layout, scrollTop: number) {
  const stride = layout.cardHeight + layout.gap;
  const top = scrollTop - layout.top;
  return {
    first: Math.max(0, Math.floor(top / stride) - overscan),
    end: Math.ceil((top + layout.viewportHeight) / stride) + overscan,
  };
}

export function useVirtualAssetGrid(count: number, list: boolean, tileSize: number) {
  const viewportRef = useRef<HTMLDivElement>(null);
  const gridRef = useRef<HTMLDivElement>(null);
  const [layout, setLayout] = useState<Layout | null>(null);
  const [rows, setRows] = useState({ first: 0, end: 0 });
  const hasAssets = count > 0;

  function updateRows(current: Layout, scrollTop: number) {
    const next = visibleRows(current, scrollTop);
    setRows((previous) => previous.first === next.first && previous.end === next.end ? previous : next);
  }

  useLayoutEffect(() => {
    const viewport = viewportRef.current;
    const grid = gridRef.current;
    if (!hasAssets || !viewport || !grid) return;

    function update(viewport: HTMLDivElement, grid: HTMLDivElement) {
      const next = measure(viewport, grid, tileSize);
      setLayout((previous) => previous && Object.entries(next).every(([key, value]) => previous[key as keyof Layout] === value)
        ? previous : next);
      updateRows(next, viewport.scrollTop);
    }

    const refresh = () => update(viewport, grid);
    refresh();
    const observer = new ResizeObserver(refresh);
    observer.observe(viewport);
    observer.observe(grid);
    window.addEventListener('resize', refresh);
    return () => {
      observer.disconnect();
      window.removeEventListener('resize', refresh);
    };
  }, [hasAssets, list, tileSize]);

  const columns = layout?.columns ?? 1;
  const rowCount = Math.ceil(count / columns);
  const firstIndex = Math.min(rows.first, Math.max(0, rowCount - 1)) * columns;

  function scroll() {
    const viewport = viewportRef.current;
    if (layout && viewport) updateRows(layout, viewport.scrollTop);
  }

  function reveal(index: number) {
    const viewport = viewportRef.current;
    if (!layout || !viewport) return;
    const top = layout.top + cardPosition(layout, index).y;
    const bottom = top + layout.cardHeight;
    if (top < viewport.scrollTop) viewport.scrollTop = top;
    else if (bottom > viewport.scrollTop + viewport.clientHeight) viewport.scrollTop = bottom - viewport.clientHeight;
    scroll();
  }

  function intersectingIndices(area: Rectangle) {
    if (!layout) return [];
    const stride = layout.cardHeight + layout.gap;
    const firstRow = Math.max(0, Math.ceil((area.y - layout.top - layout.cardHeight) / stride));
    const lastRow = Math.min(rowCount - 1, Math.floor((area.y + area.height - layout.top) / stride));
    const indices: number[] = [];
    for (let index = firstRow * columns; index < Math.min(count, (lastRow + 1) * columns); index++) {
      const left = layout.left + cardPosition(layout, index).x;
      if (area.x <= left + layout.cardWidth && area.x + area.width >= left) indices.push(index);
    }
    return indices;
  }

  return {
    viewportRef, gridRef, scroll, reveal, intersectingIndices,
    firstIndex,
    endIndex: layout ? Math.min(count, rows.end * columns) : 0,
    height: layout ? Math.max(0, rowCount * (layout.cardHeight + layout.gap) - layout.gap) : 0,
    cardStyle(index: number) {
      if (!layout) return undefined;
      const { x, y } = cardPosition(layout, index);
      return { left: x, top: y, width: layout.cardWidth, height: layout.cardHeight };
    },
  };
}
