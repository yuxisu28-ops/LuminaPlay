export interface WebLoginRequest {
  url: string;
  title: string;
  urlPrefix: string;
  cookieNames: Array<string>;
  resolve: (result: Map<string, Object> | null) => void;
}

class WebLoginCoordinatorImpl {
  private pending: WebLoginRequest | null = null;
  private finished: boolean = false;

  setRequest(request: WebLoginRequest): void {
    if (this.pending != null && !this.finished) {
      const prev = this.pending;
      this.pending = null;
      this.finished = true;
      prev.resolve(null);
    }
    this.pending = request;
    this.finished = false;
  }

  getRequest(): WebLoginRequest | null {
    return this.pending;
  }

  finish(result: Map<string, Object> | null): void {
    if (this.finished || this.pending == null) {
      return;
    }
    this.finished = true;
    const req = this.pending;
    this.pending = null;
    req.resolve(result);
  }
}

export const webLoginCoordinator = new WebLoginCoordinatorImpl();
