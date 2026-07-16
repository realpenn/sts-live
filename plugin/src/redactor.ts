const structuredPatterns: Array<{ expression: RegExp; replacement: string }> = [
  {
    expression: /(authorization\s*[:=]\s*(?:bearer|token)\s+)[^\s,;]+/gi,
    replacement: "$1[REDACTED]",
  },
  {
    expression: /(x-goog-api-key\s*[:=]\s*)[^\s,;]+/gi,
    replacement: "$1[REDACTED]",
  },
  {
    expression: /("(?:session[_-]?token|ephemeral[_-]?token|api[_-]?key)"\s*:\s*")([^"]*)(")/gi,
    replacement: "$1[REDACTED]$3",
  },
  {
    expression: /\b(session[_-]?token|ephemeral[_-]?token|api[_-]?key)\b(\s*[:=]\s*)[^\s,;}\"]+/gi,
    replacement: "$1$2[REDACTED]",
  },
];

export class Redactor {
  private readonly secrets: string[] = [];

  constructor(secrets: string[] = []) {
    for (const secret of secrets) this.addSecret(secret);
  }

  addSecret(secret: string): void {
    if (secret.length > 0 && this.secrets.indexOf(secret) < 0) {
      this.secrets.push(secret);
      this.secrets.sort((left, right) => right.length - left.length);
    }
  }

  redact(input: string): string {
    let output = input;
    for (const pattern of structuredPatterns) {
      output = output.replace(pattern.expression, pattern.replacement);
    }
    for (const secret of this.secrets) {
      output = output.split(secret).join("[REDACTED]");
    }
    return output;
  }
}
