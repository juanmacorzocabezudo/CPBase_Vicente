pageextension 60021 "CP Vendor List" extends "Vendor List"
{
    layout
    {
        addafter("Phone No.")
        {
            field(CPEmail; Rec."E-Mail")
            {
                ApplicationArea = All;
            }
        }
    }
}
