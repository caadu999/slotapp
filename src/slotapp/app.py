from fastapi import FastAPI

from slotapp.database import SessionDep
from slotapp.settings import SettingsDep

app = FastAPI()


@app.get("/")
async def hello_world(settings: SettingsDep):
    return {"message": settings.message}


@app.get("/health")
async def health_check(session: SessionDep):
    pass
