-- Words never used in topic labels: English function words and common language keywords
local M = {}

local LISTS = {
    english = [[
        about above after again against all also although among and any are aren around because been
        before being below between both but can cannot could did didn does doesn doing don down
        during each either else even ever every few for from further had hadn has hasn have haven
        having her here hers herself him himself his how however into its itself just let lets like
        many may might more most much must need not now off once one only onto other others our ours
        ourselves out over own per same shall she should shouldn since some such than that the their
        theirs them themselves then there these they this those though through thus too toward under
        until upon use used uses using very via was wasn way well were weren what when where whether
        which while who whom whose why will with within without won would wouldn yes yet you your
        yours yourself yourselves
    ]],
    keywords = [[
        and async await auto bool boolean break case catch char class const constexpr continue def
        default del delete elif elseif else end enum except export extends extern false final finally
        float fn for foreach from func function global goto if impl implements import in include
        inline int interface lambda let local long loop match mod module mut namespace new nil none
        nonlocal not null nullptr operator or package pass private protected pub public raise ref
        repeat return self short signed sizeof static struct super switch template then this throw
        throws trait true try type typedef typename typeof union unless unsigned until use using var
        virtual void volatile where while with yield
    ]],
}

M.set = {}
for _, list in pairs(LISTS) do
    for w in list:gmatch("%S+") do
        M.set[w] = true
    end
end

return M
