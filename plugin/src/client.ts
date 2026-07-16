import type {
  ClientMessage,
  Rendezvous,
  ServerMessage,
} from "./protocol";

export type SidecarClientHandlers = {
  onMessage(message: ServerMessage): void;
  onDisconnect(): void;
};

export interface SidecarClient {
  send(message: ClientMessage): Promise<void>;
  health(): Promise<boolean>;
  close(): Promise<void>;
}

export interface SidecarClientFactory {
  connect(
    rendezvous: Rendezvous,
    handlers: SidecarClientHandlers,
  ): Promise<SidecarClient>;
}

export function authorizationHeader(rendezvous: Rendezvous): {
  Authorization: string;
} {
  return { Authorization: `Bearer ${rendezvous.session_token}` };
}
