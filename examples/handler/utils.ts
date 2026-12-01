// Shared utility functions for handler examples

import { nominal } from "zttp:core";
import type { Nominal } from "zttp:core";
import { stringifyJson } from "zttp:json";

declare const greetingNameBrand: unique symbol;
export type GreetingName = Nominal<string, typeof greetingNameBrand>;
declare const greetingTextBrand: unique symbol;
export type GreetingText = Nominal<string, typeof greetingTextBrand>;
export type JsonData = { greeting: GreetingText; status: string };
declare const jsonTextBrand: unique symbol;
export type JsonText = Nominal<string, typeof jsonTextBrand>;

export function greet(name: GreetingName): GreetingText {
  return nominal<GreetingText>(["Hello, ", name, "!"].join(""));
}

export function formatJson(data: JsonData): JsonText {
  const text = stringifyJson(data);
  if (text.ok) {
    const encoded = text.value;
    if (typeof encoded === "string") {
      return nominal<JsonText>(encoded);
    }
  }
  return nominal<JsonText>("{}");
}
