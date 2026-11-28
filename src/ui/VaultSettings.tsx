import { useEffect, useRef } from 'react';
import { X } from 'lucide-react';
import type { VaultInfo } from '../domain/assets';
import type { Notice } from './asset-view';
import { ToastBanner } from './WorkspaceControls';

export function VaultSettings({ vault, busy, notice, onOpenFolder, onChangeLocation, onClose, onDismissNotice }: {
  vault: VaultInfo | null;
  busy: boolean;
  notice: Notice | null;
  onOpenFolder(): void;
  onChangeLocation(): void;
  onClose(): void;
  onDismissNotice(): void;
}) {
  const dialog = useRef<HTMLDialogElement>(null);
  useEffect(() => {
    if (!dialog.current?.open) dialog.current?.showModal();
  }, []);

  return <dialog ref={dialog} className="vault-settings" aria-labelledby="vault-settings-title"
    onClose={onClose} onCancel={(event) => { if (busy) event.preventDefault(); }}>
    <header className="vault-settings-header">
      <h2 id="vault-settings-title">设置</h2>
      <button type="button" className="icon-button" aria-label="关闭设置" disabled={busy}
        autoFocus onClick={() => dialog.current?.close()}><X size={16} /></button>
    </header>
    <section className="vault-settings-content" aria-label="托管库">
      <h3>托管库位置</h3>
      <code className="vault-settings-path">{vault?.vaultPath ?? '正在读取路径…'}</code>
      <p>应用会先复制并校验托管素材，切换位置后移除已迁移的旧副本。旧目录中的其他文件会保留。</p>
      {busy && <p role="status">正在处理托管库位置，请稍候…</p>}
    </section>
    {notice && <ToastBanner notice={notice} onClose={onDismissNotice} />}
    <footer className="vault-settings-actions">
      <button type="button" disabled={busy || !vault} onClick={onOpenFolder}>在 Finder 中打开</button>
      <button type="button" className="primary-button" disabled={busy || !vault} onClick={onChangeLocation}>更改位置…</button>
    </footer>
  </dialog>;
}
