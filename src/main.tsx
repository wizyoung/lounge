import { useCallback, useEffect, useState } from 'react';
import { createRoot } from 'react-dom/client';
import type { Command, Interaction, State } from './mygo';
import {
  connectRemote,
  getState,
  initialState,
  isRemote,
  onDesktopState,
  sendCommand,
} from './shared/api';
import { Icon } from './shared/icons';
import { TVHome } from './tv/TVHome';
import { RemoteApp } from './remote/RemoteApp';
import './style.css';

function App() {
  const [state, setState] = useState<State>(initialState);
  const [interaction, setInteraction] = useState<Interaction>({
    input: null,
    pointerReady: true,
  });
  const [connected, setConnected] = useState(!isRemote);
  const [authError, setAuthError] = useState('');
  const [toast, setToast] = useState('');

  const applyState = useCallback((next: State) => {
    setState((prev) =>
      next.revision >= prev.revision || next.revision <= 2 || prev.sources.length === 0 ? next : prev,
    );
  }, []);

  const showToast = useCallback((msg: string) => {
    setToast(msg);
  }, []);

  useEffect(() => {
    if (!toast) return;
    const timer = setTimeout(() => setToast(''), 3200);
    return () => clearTimeout(timer);
  }, [toast]);

  const dispatch = useCallback(
    async (command: Command): Promise<boolean> => {
      try {
        const next = await sendCommand(command);
        if (next && next.sources && next.sources.length > 0) applyState(next);
        setToast('');
        return true;
      } catch (err) {
        showToast(err instanceof Error ? err.message : '操作失败，请重试');
        return false;
      }
    },
    [applyState, showToast],
  );

  useEffect(() => {
    if (isRemote) {
      return connectRemote({
        onState: applyState,
        onInteraction: setInteraction,
        onStatus: (ok, err) => {
          setConnected(ok);
          setAuthError(err || '');
        },
        onError: showToast,
      });
    }

    let alive = true;
    void getState().then((s) => {
      if (alive) applyState(s);
    });
    const off = onDesktopState(applyState);
    return () => {
      alive = false;
      off();
    };
  }, [applyState, showToast]);

  return (
    <>
      {isRemote ? (
        <RemoteApp
          state={state}
          interaction={interaction}
          connected={connected}
          authError={authError}
          send={dispatch}
        />
      ) : (
        <TVHome state={state} send={dispatch} />
      )}

      {toast && (
        <div className="app-toast" role="alert">
          <span>{toast}</span>
          <button onClick={() => setToast('')} aria-label="关闭提示">
            <Icon name="close" size={16} />
          </button>
        </div>
      )}
    </>
  );
}

createRoot(document.getElementById('root')!).render(<App />);
