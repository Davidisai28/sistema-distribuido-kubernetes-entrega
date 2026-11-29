const catalogFetch = globalThis.catalogFetch ?? fetch;

const wait = (milliseconds) => new Promise((resolve) => setTimeout(resolve, milliseconds));

const loadProducts = async () => {
  const status = document.getElementById("status");
  try {
    let response;
    for (let attempt = 0; attempt < 12; attempt += 1) {
      response = await catalogFetch("/api/products/cheapest");
      if (response.status !== 503 || response.headers.get("Retry-After") !== "1") break;
      status.textContent = "Preparing the catalog...";
      if (attempt < 11) await wait(1000);
    }

    if (!response.ok) throw new Error("The catalog API is unavailable.");
    const products = await response.json();
    status.textContent = "";
    const list = document.getElementById("products");
    list.replaceChildren();
    for (const product of products) {
      const item = document.createElement("li");
      item.textContent = `${product.name} — $${Number(product.price).toFixed(2)}`;
      list.appendChild(item);
    }
  } catch (error) {
    status.textContent = error.message;
  }
};

const loadReviews = async () => {
  const status = document.getElementById("reviews-status");
  try {
    const response = await catalogFetch("/api/products/ST-001/reviews");

    if (!response.ok) throw new Error("The reviews API is unavailable.");
    const { reviews } = await response.json();
    status.textContent = reviews.length === 0 ? "No reviews yet." : "";
    const list = document.getElementById("reviews");
    list.replaceChildren();
    for (const review of reviews) {
      const item = document.createElement("li");
      item.textContent = `${review.reviewer} — ${review.rating}/5: ${review.comment}`;
      list.appendChild(item);
    }
  } catch (error) {
    status.textContent = error.message;
  }
};

const reviewForm = document.getElementById("review-form");
let submission;
reviewForm?.addEventListener("submit", async (event) => {
  event.preventDefault();
  const status = document.getElementById("review-submit-status");
  const button = reviewForm.querySelector("button");
  const values = new FormData(reviewForm);
  const body = JSON.stringify({
    reviewer: values.get("reviewer"),
    rating: Number(values.get("rating")),
    comment: values.get("comment"),
  });
  if (submission?.body !== body) {
    const bytes = crypto.getRandomValues(new Uint8Array(16));
    submission = { body, key: Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("") };
  }
  status.textContent = "Submitting review...";
  button.disabled = true;
  try {
    const endpoint = "/api/products/ST-001/reviews";
    const response = await catalogFetch(endpoint, {
      method: "POST",
      headers: { "Content-Type": "application/json", "Idempotency-Key": submission.key },
      body,
    });
    const payload = await response.json();
    if (!response.ok) throw new Error(payload.error || "Unable to submit review.");
    if (response.status === 202) {
      status.textContent = "Review accepted and awaiting processing.";
      let processed = false;
      for (let attempt = 0; attempt < 10; attempt += 1) {
        await wait(1000);
        const result = await catalogFetch(`${endpoint}/${encodeURIComponent(payload.id)}`, { cache: "no-store" });
        if (result.ok) {
          processed = true;
          break;
        }
      }
      if (!processed) {
        status.textContent = "Review accepted. Check back shortly for your published review.";
        return;
      }
    }
    status.textContent = "Review published.";
    reviewForm.reset();
    submission = undefined;
    await loadReviews();
  } catch (error) {
    status.textContent = error.message;
  } finally {
    button.disabled = false;
  }
});

const queryEndpoint = async (path, method = "GET") => {
  const status = document.getElementById("api-result-status");
  const result = document.getElementById("api-result");
  status.textContent = "Request in progress...";
  result.textContent = "";
  try {
    const response = await catalogFetch(`/api${path}`, { method });

    const payload = await response.json();
    result.textContent = JSON.stringify(payload, null, 2);
    status.textContent = `${method} ${path} — HTTP ${response.status}`;
  } catch (error) {

    status.textContent = error.message;
  }
};

document.getElementById("query-api").addEventListener("click", () => {
  void queryEndpoint(document.getElementById("api-endpoint").value);
});

document.getElementById("clear-cache").addEventListener("click", () => {
  void queryEndpoint("/cache/clear", "POST");
});

void Promise.all([loadProducts(), loadReviews()]);
