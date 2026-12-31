import { useEffect, useRef, useState } from 'react';
import { api } from './api';
import { supabase } from './supabase';

let channels = 0;

/** Sent by the Support page so the menu count follows it at once. */
export const SUPPORT_LOADED = 'support-loaded';

/**
 * Calls onChange when a driver or admin writes, reads or resolves something.
 * The timer covers anything the live connection misses.
 */
export function useSupportChanges(onChange: () => void, everyMs = 20000) {
  const latest = useRef(onChange);
  latest.current = onChange;

  useEffect(() => {
    let wait: ReturnType<typeof setTimeout> | undefined;
    const changed = () => {
      clearTimeout(wait);
      wait = setTimeout(() => latest.current(), 200);
    };
    const channel = supabase
      .channel(`support-${++channels}`)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'support_threads' }, changed)
      .on('postgres_changes', { event: '*', schema: 'public', table: 'support_messages' }, changed)
      .subscribe();
    const timer = setInterval(() => latest.current(), everyMs);
    const back = () => {
      if (document.visibilityState === 'visible') latest.current();
    };
    document.addEventListener('visibilitychange', back);
    return () => {
      clearTimeout(wait);
      clearInterval(timer);
      document.removeEventListener('visibilitychange', back);
      supabase.removeChannel(channel);
    };
  }, [everyMs]);
}

/** Conversations with a driver message nobody has read. Shown in the menu. */
export function useSupportUnread(): number {
  const [unread, setUnread] = useState(0);
  const load = () => {
    api
      .get<{ unread: number }>('/api/records?type=support&count=1')
      .then((d) => setUnread(d.unread))
      .catch(() => {}); // the Support page itself shows errors
  };
  useEffect(() => {
    load();
    // The Support page has just loaded something newer.
    window.addEventListener(SUPPORT_LOADED, load);
    return () => window.removeEventListener(SUPPORT_LOADED, load);
  }, []);
  useSupportChanges(load, 60000);
  return unread;
}
