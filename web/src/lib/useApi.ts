import { useMemo } from 'react';
import { ReaderPodApiClient } from './api';
import { useReaderPodAuth } from './auth';

export function useApi(): ReaderPodApiClient {
  const { getToken } = useReaderPodAuth();
  return useMemo(() => new ReaderPodApiClient({ getToken }), [getToken]);
}
