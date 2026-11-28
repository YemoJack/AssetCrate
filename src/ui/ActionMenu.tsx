import { useLayoutEffect, useRef, useState } from 'react';
import type { MouseEvent, ReactNode } from 'react';
import { Ellipsis } from 'lucide-react';

export type MenuItem = { label: string; run(): void; danger?: boolean; icon?: ReactNode };
type Menu = { items: MenuItem[]; left: number; top: number; focusBack: HTMLElement };
export type OpenMenu = (event: MouseEvent<HTMLElement>, items: MenuItem[]) => void;

export function useActionMenu() {
  const [menu, setMenu] = useState<Menu | null>(null);
  const open: OpenMenu = (event, items) => {
    if (!items.length) return;
    event.preventDefault();
    event.stopPropagation();
    const focusBack = event.currentTarget.matches('button')
      ? event.currentTarget : event.currentTarget.querySelector<HTMLElement>('.nav-item, .asset-card-main') ?? event.currentTarget;
    const rect = focusBack.getBoundingClientRect();
    const point = event.type === 'contextmenu' && (event.clientX || event.clientY)
      ? { left: event.clientX, top: event.clientY } : { left: rect.left, top: rect.bottom + 4 };
    setMenu({ ...point, items, focusBack });
  };
  return { menu, open, close: () => setMenu(null) };
}

export function ActionMenu({ menu, onClose }: { menu: Menu; onClose(): void }) {
  const popup = useRef<HTMLDivElement>(null);
  const closing = useRef(false);
  useLayoutEffect(() => {
    const element = popup.current;
    if (!element) return;
    closing.current = false;
    if (!element.matches(':popover-open')) element.showPopover();
    element.style.left = `${Math.max(8, Math.min(menu.left, innerWidth - element.offsetWidth - 8))}px`;
    element.style.top = `${Math.max(8, Math.min(menu.top, innerHeight - element.offsetHeight - 8))}px`;
    element.querySelector('button')?.focus();
  }, [menu]);

  function close(refocus: boolean) {
    closing.current = true;
    onClose();
    if (refocus && menu.focusBack.isConnected) menu.focusBack.focus();
  }

  return <div ref={popup} popover="auto" className="action-menu" role="menu" aria-label="更多操作"
    onToggle={(event) => { if (event.newState === 'closed' && !closing.current) close(false); }}
    onKeyDown={(event) => {
      const buttons = Array.from(popup.current?.querySelectorAll('button') ?? []);
      const index = buttons.findIndex((button) => button === document.activeElement);
      if (event.key === 'Escape') {
        event.preventDefault();
        close(true);
      } else if (['ArrowDown', 'ArrowUp', 'Home', 'End'].includes(event.key)) {
        event.preventDefault();
        const next = event.key === 'Home' ? 0 : event.key === 'End' ? buttons.length - 1
          : (index + (event.key === 'ArrowDown' ? 1 : -1) + buttons.length) % buttons.length;
        buttons[next]?.focus();
      }
    }}>
    {menu.items.map((item) => <button key={item.label} type="button" role="menuitem" className={item.danger ? 'danger-button' : ''}
      onClick={() => { close(true); item.run(); }}>{item.icon}{item.label}</button>)}
  </div>;
}

export function MoreButton({ label, items, open, className = '' }: {
  label: string; items: MenuItem[]; open: OpenMenu; className?: string;
}) {
  return <button type="button" className={`icon-button more-button ${className}`} aria-label={label} title={label}
    aria-haspopup="menu" onClick={(event) => open(event, items)}><Ellipsis size={16} /></button>;
}
