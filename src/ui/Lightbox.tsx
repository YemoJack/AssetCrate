import { useEffect, useRef, useState } from 'react';
import { ChevronLeft, ChevronRight, X } from 'lucide-react';
import type { Asset } from '../domain/assets';
import { formatDimensions, formatSize } from './asset-view';
import type { Notice } from './asset-view';
import { ToastBanner } from './WorkspaceControls';

export function Lightbox({ asset, previewUrl, notice, busy, canNavigate, onStep, onClose, onExport, onCopy, onDismissNotice }: {
  asset: Asset;
  previewUrl: string;
  notice: Notice | null;
  busy: boolean;
  canNavigate: boolean;
  onStep(direction: -1 | 1): void;
  onClose(): void;
  onExport(): void;
  onCopy(): void;
  onDismissNotice(): void;
}) {
  const dialog = useRef<HTMLDialogElement>(null);
  const stage = useRef<HTMLDivElement>(null);
  const [background, setBackground] = useState('checkerboard-bg');
  const [zoom, setZoom] = useState<number | null>(null);
  const [fit, setFit] = useState(1);
  const scale = zoom ?? fit;

  useEffect(() => {
    const element = dialog.current;
    if (!element?.open) element?.showModal();
  }, []);

  useEffect(() => {
    const element = stage.current;
    if (!element) return;
    function measure() {
      const { clientWidth, clientHeight } = element!;
      setFit(Math.max(0.02, Math.min(1, (clientWidth - 32) / Math.max(1, asset.width), (clientHeight - 32) / Math.max(1, asset.height))));
    }
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(element);
    return () => observer.disconnect();
  }, [asset.width, asset.height]);

  useEffect(() => {
    const element = stage.current;
    if (!element) return;
    function onWheel(event: WheelEvent) {
      if (!event.deltaY) return;
      event.preventDefault();
      const factor = event.deltaY < 0 ? 1.12 : 1 / 1.12;
      setZoom((current) => Math.max(0.02, Math.min(8, (current ?? fit) * factor)));
    }
    element.addEventListener('wheel', onWheel, { passive: false });
    return () => element.removeEventListener('wheel', onWheel);
  }, [fit]);

  function step(direction: -1 | 1) {
    if (!canNavigate) return;
    setZoom(null);
    onStep(direction);
  }

  return <dialog ref={dialog} className="lightbox" aria-labelledby="preview-title" onClose={onClose}
    onKeyDown={(event) => {
      if (event.nativeEvent.isComposing || (event.target as HTMLElement).matches('input, select, textarea')) return;
      if (event.code === 'Space') {
        event.preventDefault();
        dialog.current?.close();
      } else if (event.key === 'ArrowLeft' || event.key === 'ArrowRight') {
        event.preventDefault();
        step(event.key === 'ArrowLeft' ? -1 : 1);
      }
    }}>
    <header className="lightbox-header">
      <h2 id="preview-title">{asset.name}</h2>
      <div className="lightbox-navigation">
        <button type="button" className="icon-button" aria-label="上一张" disabled={!canNavigate} onClick={() => step(-1)}><ChevronLeft size={17} /></button>
        <button type="button" className="icon-button" aria-label="下一张" disabled={!canNavigate} onClick={() => step(1)}><ChevronRight size={17} /></button>
        <button type="button" className="icon-button" aria-label="关闭预览" autoFocus onClick={() => dialog.current?.close()}><X size={16} /></button>
      </div>
    </header>
    <div ref={stage} className={`preview-stage ${background}`}>
      {(previewUrl || asset.previewUrl) ? <img src={previewUrl || asset.previewUrl} alt={asset.name}
        draggable={false} style={{ width: Math.max(1, asset.width * scale), height: Math.max(1, asset.height * scale) }} />
        : <p className="preview-unavailable">原图不可用</p>}
    </div>
    {notice && <ToastBanner notice={notice} onClose={onDismissNotice} />}
    <footer className="lightbox-toolbar">
      <div className="preview-segment" aria-label="预览背景">
        {([['checkerboard-bg', '棋盘格'], ['preview-black', '黑色'], ['preview-white', '白色']] as const)
          .map(([value, label]) => <button type="button" key={value} aria-pressed={background === value}
            onClick={() => setBackground(value)}>{label}</button>)}
      </div>
      <div className="preview-segment" aria-label="缩放">
        <button type="button" aria-pressed={zoom === null} onClick={() => setZoom(null)}>适应窗口</button>
        <button type="button" aria-pressed={zoom === 1} onClick={() => setZoom(1)}>100%</button>
        <output aria-label="当前缩放">{Math.round(scale * 100)}%</output>
      </div>
      <span className="lightbox-specs">{formatDimensions(asset)} · {formatSize(asset.size)}</span>
      <div className="preview-actions">
        <button type="button" disabled={busy || asset.fileStatus !== 'ok'} onClick={onCopy}>复制图片</button>
        <button type="button" className="primary-button" disabled={busy || asset.fileStatus !== 'ok'} onClick={onExport}>导出…</button>
      </div>
    </footer>
  </dialog>;
}
