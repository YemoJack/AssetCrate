import { useRef, useState } from 'react';

type SelectionKeys = { shiftKey: boolean; metaKey: boolean; ctrlKey: boolean };

export function useAssetSelection(visibleIds: string[]) {
  const [checkedIds, setChecked] = useState<Set<string>>(() => new Set());
  const anchor = useRef<string | null>(null);
  const allVisibleChecked = visibleIds.length > 0 && visibleIds.every((id) => checkedIds.has(id));

  function check(id: string, keys?: SelectionKeys) {
    const start = anchor.current ? visibleIds.indexOf(anchor.current) : -1;
    const end = visibleIds.indexOf(id);
    if (keys?.shiftKey && start !== -1 && end !== -1) {
      const range = visibleIds.slice(Math.min(start, end), Math.max(start, end) + 1);
      setChecked((current) => new Set([...current, ...range]));
      return;
    }
    anchor.current = id;
    setChecked((current) => {
      const next = new Set(current);
      if (next.has(id)) next.delete(id);
      else next.add(id);
      return next;
    });
  }

  function setFocus(id: string) {
    anchor.current = id;
  }

  function clear() {
    anchor.current = null;
    setChecked(new Set());
  }

  function selectVisible(toggle = false) {
    setChecked((current) => {
      const next = new Set(current);
      for (const id of visibleIds) {
        if (toggle && allVisibleChecked) next.delete(id);
        else next.add(id);
      }
      return next;
    });
  }

  function remove(ids: Set<string>) {
    setChecked((current) => new Set([...current].filter((id) => !ids.has(id))));
  }

  function marquee(ids: string[], previous: Set<string>) {
    setChecked(new Set([...previous, ...ids]));
  }

  return { checkedIds, allVisibleChecked, check, setFocus, clear, selectVisible, remove, marquee };
}
