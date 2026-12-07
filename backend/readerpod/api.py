from ninja import NinjaAPI

api = NinjaAPI(
    title="ReaderPod Multi-Source Content Import & Library API",
    version="0.2.0",
)


@api.get("/health", auth=None)
def health(request):
    return {"status": "ok", "service": "readerpod-backend"}
