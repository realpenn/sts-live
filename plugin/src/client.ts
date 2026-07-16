import type {
  ClientMessage,
  Rendezvous,
  ServerMessage,
} from "./protocol";
import {
  decodeHTTPEventBatch,
  decodeHTTPOpenResponse,
} from "./http-wire";
import type { SidecarHealthProbe } from "./sidecar";

export type HTTPRequestOptions = {
  params: Record<string, string>;
  headers: Record<string, string>;
  data: unknown;
};

export type HTTPResponse = {
  text: string;
  data: unknown;
  statusCode: number;
  reason: string;
};

export interface HTTPPort {
  get(url: string, options: HTTPRequestOptions): Promise<HTTPResponse>;
  post(url: string, options: HTTPRequestOptions): Promise<HTTPResponse>;
}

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

export class IINAHTTPHealthProbe implements SidecarHealthProbe {
  constructor(private readonly http: HTTPPort) {}

  async check(rendezvous: Rendezvous): Promise<boolean> {
    try {
      const result = await this.http.get(
        `${baseURL(rendezvous)}/v1/health`,
        requestOptions(authorizationHeader(rendezvous)),
      );
      return result.statusCode === 200;
    } catch {
      return false;
    }
  }
}

export class IINAHTTPSidecarClientFactory implements SidecarClientFactory {
  constructor(private readonly http: HTTPPort) {}

  async connect(
    rendezvous: Rendezvous,
    handlers: SidecarClientHandlers,
  ): Promise<SidecarClient> {
    const root = baseURL(rendezvous);
    const opened = await this.http.post(
      `${root}/v1/client/open`,
      requestOptions(authorizationHeader(rendezvous)),
    );
    requireStatus(opened, 201, "client open failed");
    const payload = decodeHTTPOpenResponse(responsePayload(opened));
    const client = new IINAHTTPSidecarClient(
      this.http,
      root,
      rendezvous,
      payload.client_id,
      payload.next_sequence,
      handlers,
    );
    client.start();
    return client;
  }
}

class IINAHTTPSidecarClient implements SidecarClient {
  private cursor: number;
  private closed = false;
  private disconnectNotified = false;
  private consecutivePollFailures = 0;
  private sendTail: Promise<void> = Promise.resolve();

  constructor(
    private readonly http: HTTPPort,
    private readonly root: string,
    private readonly rendezvous: Rendezvous,
    private readonly clientID: string,
    initialCursor: number,
    private readonly handlers: SidecarClientHandlers,
  ) {
    this.cursor = initialCursor;
  }

  start(): void {
    void this.pollLoop();
  }

  send(message: ClientMessage): Promise<void> {
    if (this.closed) throw new Error("sidecar client is closed");
    const operation = this.sendTail.then(async () => {
      if (this.closed) throw new Error("sidecar client is closed");
      const result = await this.http.post(
        `${this.root}/v1/message`,
        requestOptions({
          ...authorizationHeader(this.rendezvous),
          "X-STS-Client-ID": this.clientID,
          "Content-Type": "application/json",
        }, message),
      );
      requireStatus(result, 202, "message rejected");
    });
    this.sendTail = operation.catch(() => undefined);
    return operation;
  }

  async health(): Promise<boolean> {
    if (this.closed) return false;
    try {
      const result = await this.http.get(
        `${this.root}/v1/health`,
        requestOptions(authorizationHeader(this.rendezvous)),
      );
      return result.statusCode === 200;
    } catch {
      return false;
    }
  }

  async close(): Promise<void> {
    if (this.closed) return;
    this.closed = true;
    const result = await this.http.post(
      `${this.root}/v1/client/close`,
      requestOptions({
        ...authorizationHeader(this.rendezvous),
        "X-STS-Client-ID": this.clientID,
      }),
    );
    if (result.statusCode !== 204 && result.statusCode !== 404) {
      throw new Error("client close failed");
    }
  }

  private async pollLoop(): Promise<void> {
    while (!this.closed) {
      try {
        await this.pollOnce();
        this.consecutivePollFailures = 0;
      } catch {
        if (this.closed) return;
        this.consecutivePollFailures += 1;
        if (this.consecutivePollFailures >= 3) {
          this.closed = true;
          this.notifyDisconnect();
          return;
        }
      }
    }
  }

  private async pollOnce(): Promise<void> {
    const requestedCursor = this.cursor;
    const result = await this.http.get(
      `${this.root}/v1/events`,
      requestOptions({
        ...authorizationHeader(this.rendezvous),
        "X-STS-Client-ID": this.clientID,
        "X-STS-Event-Cursor": String(requestedCursor),
      }),
    );
    if (this.closed) return;
    requireStatus(result, 200, "event poll failed");
    const batch = decodeHTTPEventBatch(responsePayload(result));

    for (const event of batch.events) {
      if (event.sequence <= this.cursor) continue;
      if (event.sequence !== this.cursor + 1) {
        throw new TypeError("event sequence contains a gap");
      }
      this.handlers.onMessage(event.message);
      this.cursor = event.sequence;
    }
    if (batch.next_sequence !== this.cursor) {
      throw new TypeError("event cursor did not reach next_sequence");
    }
  }

  private notifyDisconnect(): void {
    if (this.disconnectNotified) return;
    this.disconnectNotified = true;
    this.handlers.onDisconnect();
  }
}

function baseURL(rendezvous: Rendezvous): string {
  return `http://127.0.0.1:${rendezvous.port}`;
}

function requestOptions(
  headers: Record<string, string>,
  data: unknown = {},
): HTTPRequestOptions {
  return { params: {}, headers, data };
}

function responsePayload(response: HTTPResponse): unknown {
  if (response.data !== null && response.data !== undefined) return response.data;
  if (response.text.length === 0) throw new TypeError("HTTP response body is empty");
  return JSON.parse(response.text) as unknown;
}

function requireStatus(
  response: HTTPResponse,
  expected: number,
  message: string,
): void {
  if (response.statusCode !== expected) throw new Error(message);
}
