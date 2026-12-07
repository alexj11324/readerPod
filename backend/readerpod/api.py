from ninja import NinjaAPI

from apps.accounts.auth import ClerkBearerAuth
from apps.ingestion.api import router as ingestion_router
from apps.library.api import router as library_router

clerk_auth = ClerkBearerAuth()

api = NinjaAPI(
    title="ReaderPod Multi-Source Content Import & Library API",
    version="0.2.0",
    auth=clerk_auth,
)

api.add_router("/library", library_router, tags=["library"])
api.add_router("/feeds", ingestion_router, tags=["feeds"])


@api.get("/health", auth=None)
def health(request):
    return {"status": "ok", "service": "readerpod-backend"}
