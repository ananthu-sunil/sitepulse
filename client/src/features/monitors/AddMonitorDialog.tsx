import { useId, useState, type FormEvent } from "react";
import { useNavigate } from "react-router";
import { Dialog } from "../../components/Dialog";
import { Icon } from "../../components/Icon";
import { ApiError, errorMessage } from "../../services/api-client";
import { invalidateResources, setResourceData } from "../../services/resource";
import { sitepulseApi } from "../../services/sitepulse-api";
import { validateMonitorUrl } from "../../services/validation";

/** Message for a failed POST /targets, using the server's answer. */
function createErrorMessage(error: unknown): string {
  if (error instanceof ApiError && error.status === 409) return "This URL is already monitored.";
  if (error instanceof ApiError && error.status === 400) {
    const detail = error.body?.details?.find((d) => typeof d.message === "string")?.message;
    return detail ? `The server rejected this URL: ${detail}` : "The server rejected this URL.";
  }
  return errorMessage(error);
}

export function AddMonitorDialog({ open, onClose }: { open: boolean; onClose: () => void }) {
  const navigate = useNavigate();
  const inputId = useId();
  const hintId = useId();
  const errorId = useId();
  const [url, setUrl] = useState("");
  const [touched, setTouched] = useState(false);
  const [submitting, setSubmitting] = useState(false);
  const [serverError, setServerError] = useState<string | null>(null);

  const validationError = validateMonitorUrl(url);
  const fieldError = touched ? validationError : null;

  const close = () => {
    if (submitting) return;
    setUrl("");
    setTouched(false);
    setServerError(null);
    onClose();
  };

  const submit = async (event: FormEvent) => {
    event.preventDefault();
    setTouched(true);
    setServerError(null);
    if (validationError) return;
    setSubmitting(true);
    try {
      const target = await sitepulseApi.createTarget(url.trim());
      setResourceData(`monitor:${target.id}`, target);
      invalidateResources("monitors:");
      setSubmitting(false);
      setUrl("");
      setTouched(false);
      onClose();
      navigate(`/monitors/${target.id}`);
    } catch (error) {
      setSubmitting(false);
      setServerError(createErrorMessage(error));
    }
  };

  const formId = `${inputId}-form`;

  return (
    <Dialog
      open={open}
      title="Add monitor"
      description="SitePulse checks the URL every few seconds and records its availability, HTTP status and response time."
      onClose={close}
      dismissible={!submitting}
      footer={
        <>
          <button type="button" className="btn" onClick={close} disabled={submitting}>Cancel</button>
          <button type="submit" form={formId} className="btn btn-primary" disabled={submitting}>
            {submitting ? "Adding…" : "Add monitor"}
          </button>
        </>
      }
    >
      <form id={formId} onSubmit={submit} noValidate className="stack" style={{ gap: 14 }}>
        <div className="field">
          <label htmlFor={inputId}>Website URL</label>
          <input
            id={inputId}
            className="input"
            type="url"
            inputMode="url"
            autoComplete="url"
            autoFocus
            spellCheck={false}
            placeholder="https://example.com"
            value={url}
            onChange={(event) => {
              setUrl(event.target.value);
              setServerError(null);
            }}
            onBlur={() => url && setTouched(true)}
            aria-invalid={fieldError ? true : undefined}
            aria-describedby={fieldError ? errorId : hintId}
            disabled={submitting}
            required
          />
          {fieldError ? (
            <span id={errorId} className="field-error" role="alert"><Icon name="alert" size={14} />{fieldError}</span>
          ) : (
            <span id={hintId} className="field-hint">An http:// or https:// address. Private and internal addresses are not checked.</span>
          )}
        </div>
        {serverError ? <div className="banner banner-error" role="alert"><Icon name="alert" />{serverError}</div> : null}
      </form>
    </Dialog>
  );
}
