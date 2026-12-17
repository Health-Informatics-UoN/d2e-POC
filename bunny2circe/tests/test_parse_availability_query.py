import json
from pathlib import Path

from hutch_bunny.core.omop import Varcat
from hutch_bunny.core.rquest_models.availability import AvailabilityQuery


def test_parse_basic_availability_query():
    path_to_test_json = Path(__file__).parent / "fixtures" / "availability_query.json"
    with open(path_to_test_json) as f:
        query_dict = json.load(f)

    availability_query = AvailabilityQuery.model_validate(query_dict)

    assert availability_query.cohort.groups_operator == "OR"
    assert len(availability_query.cohort.groups) == 1

    group = availability_query.cohort.groups[0]
    assert group.rules_operator == "AND"
    assert len(group.rules) == 2

    person, condition = group.rules

    assert person.varcat is Varcat.PERSON
    assert person.type_ == "TEXT"
    assert person.operator == "="
    assert person.value == "8507"

    assert condition.varcat is Varcat.CONDITION
    assert condition.type_ == "TEXT"
    assert condition.operator == "="
    assert condition.value == "378001"
