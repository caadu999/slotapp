from typing import Annotated

from fastapi import Depends
from sqlalchemy import create_engine
from sqlalchemy.orm import Session

from slotapp.settings import get_settings

settings = get_settings()

engine = create_engine(str(settings.DATABASE_URL.get_secret_value()))


def get_session():
    with Session(engine) as session:
        yield session


SessionDep = Annotated[Session, Depends(get_session)]
