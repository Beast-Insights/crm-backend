// One error type for the whole app. The error middleware turns it into
// { error: { code, message, details?, request_id } } with the given HTTP status.
export class AppError extends Error {
  constructor(
    readonly code: string,
    readonly status: number,
    message: string,
    readonly details?: unknown,
  ) {
    super(message);
    this.name = 'AppError';
  }
}

export const notFound = (what: string): AppError =>
  new AppError('NOT_FOUND', 404, `${what} was not found`);
