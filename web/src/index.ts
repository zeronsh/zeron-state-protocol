import type { Client, Host } from "./client.ts";
import type { Connect, Member, Rights } from "./node.ts";

export { Client, CallFault, Undelivered, columns } from "./client.ts";
export type { Answer, Asking, AuthorsColumn, Call, CallOptions, Change, Column, Device as Who, Editor, Entry, Event, Fault, Host, Is, Query, Row, State, Status, Stored, Table, TextColumn, Values, Window } from "./client.ts";
export { where } from "./ask.ts";
export * as mirror from "./mirror.ts";
export type { Doc, Draft, Fields, Input, ListSchema, MapSchema, Mirror, Of, RecordSchema, Schema, TreeSchema } from "./mirror.ts";
export type { Match, Question, Total, Where } from "./ask.ts";
export { spaceUrl } from "./node.ts";
export { StoreLocked, Uncertain } from "./volume.ts";
export type { Connect, Member, Rights, Wire } from "./node.ts";

export interface Relay {
  key: string;
  url: string;
}

export interface Device {
  readonly id: string;
  readonly key: string;
  readonly space: string | undefined;
  join(space: string, relay: Relay): Promise<void>;
  adopt(roster: Uint8Array): Promise<boolean>;
  member(): Promise<boolean>;
  create(): Promise<string>;
  scope(signed?: boolean): Promise<number>;
  admit(key: string, scope: number, rights?: Rights): Promise<void>;
  revoke(key: string, scope?: number): Promise<void>;
  subject(key: string, subject: string): Promise<void>;
  admin(key: string, on?: boolean): Promise<void>;
  owner(key: string): Promise<void>;
  relay(key: string, url: string): Promise<void>;
  members(): Promise<Member[]>;
  usage(): Promise<{ held: number; memory: number }>;
  setCredential(credential: string | Uint8Array): Promise<void>;
  readonly connect: Connect;
  client(host?: Partial<Omit<Host, "connect">>): Client;
  local(host?: Partial<Omit<Host, "connect" | "local">>): Client;
  close(): Promise<void>;
}
