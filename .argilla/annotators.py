"""Store one annotator's entry of a record field on the server.

``PATCH /api/v1/records/{id}`` replaces the whole fields dict, so a browser that
reads the record, adds its own entry and writes the record back drops every entry
another annotator saved in between. The route registered here locks the record
row, merges only the signed-in user's entry under ``fields[field].annotators`` and
saves the record through Argilla's own update path, so saves of different
annotators on the same record run one after the other and none is lost.

Loaded at interpreter start via ``permissions.pth``. Nothing in the installed
``argilla_server`` package is edited.
"""

from typing import Any
from uuid import UUID

from fastapi import Body, Depends, FastAPI, Security
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession
from sqlalchemy.orm import selectinload

from argilla_server.api.policies.v1 import RecordPolicy, authorize
from argilla_server.api.routes import api_v1
from argilla_server.api.schemas.v1.records import RecordUpdate
from argilla_server.contexts import records
from argilla_server.database import get_async_db
from argilla_server.errors.future.base_errors import NotFoundError, UnprocessableEntityError
from argilla_server.models import Dataset, Record, User
from argilla_server.search_engine import SearchEngine, get_search_engine
from argilla_server.security import auth


class AnnotatorEntry:
    """``PUT /api/v1/records/{record_id}/fields/{field}/annotators/me`` stores the caller's entry."""

    def register(self, app: FastAPI) -> None:
        """Add the route to the Argilla v1 API ``app``."""
        app.add_api_route(
            "/records/{record_id}/fields/{field}/annotators/me",
            self.put,
            methods=["PUT"],
        )

    async def put(
        self,
        *,
        record_id: UUID,
        field: str,
        entry: dict[str, Any] = Body(...),
        db: AsyncSession = Depends(get_async_db),
        search_engine: SearchEngine = Depends(get_search_engine),
        user: User = Security(auth.get_current_user),
    ) -> dict[str, Any]:
        """Replace the caller's entry in ``fields[field].annotators`` and keep every other key."""
        # The row lock holds until update_record commits, so a concurrent save of the
        # same record waits here and then reads the fields this save wrote.
        query = (
            select(Record)
            .where(Record.id == record_id)
            .options(
                selectinload(Record.dataset).options(
                    selectinload(Dataset.questions),
                    selectinload(Dataset.metadata_properties),
                    selectinload(Dataset.vectors_settings),
                    selectinload(Dataset.fields),
                ),
                selectinload(Record.suggestions),
                selectinload(Record.responses),
                selectinload(Record.vectors),
            )
            .with_for_update(of=Record)
        )
        record = (await db.execute(query)).scalar_one_or_none()

        if record is None:
            raise NotFoundError(f"Record with id `{record_id}` not found")

        await authorize(user, RecordPolicy.update(record))
        value = record.fields.get(field)

        if not isinstance(value, dict):
            raise UnprocessableEntityError(f"Field `{field}` of record `{record_id}` holds no annotator entries")

        annotators = {**(value.get("annotators") or {}), str(user.id): entry}
        update = RecordUpdate(fields={**record.fields, field: {**value, "annotators": annotators}})
        await records.update_record(db, search_engine, record, update)

        return entry


AnnotatorEntry().register(api_v1)
